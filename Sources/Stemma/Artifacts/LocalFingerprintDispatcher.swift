import Foundation
import Logging
import NIOPosix
import ServiceLifecycle

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// SQLite owns the backlog. Notifications only wake the single consumer, so
/// repeated submissions and a crash between commit and notification are harmless.
actor LocalFingerprintDispatcher: FingerprintDispatcher, Service {
  let repository: SQLiteArtifactRepository
  let storage: S3ArtifactStorage
  private let wakeup = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
  private let logger = Logger(label: "stemma.fingerprints")
  private var active: (id: FingerprintJobID, task: Task<Void, Error>)?

  init(repository: SQLiteArtifactRepository, storage: S3ArtifactStorage) {
    self.repository = repository
    self.storage = storage
  }

  func submit(_ job: FingerprintJob) {
    wakeup.continuation.yield()
  }

  func cancel(_ id: FingerprintJobID) {
    guard let active, active.id == id else { return }
    active.task.cancel()
  }

  func run() async throws {
    // A second server must not recover a live worker's claims. The OS releases
    // this advisory lock when the owner exits, including on a process crash.
    let descriptor = try acquireLock()
    defer { close(descriptor) }
    try await repository.recoverInterruptedRequests()
    let pool = NIOThreadPool(numberOfThreads: 1)
    pool.start()
    do {
      try await cancelWhenGracefulShutdown {
        try await self.drain(pool: pool)
      }
    } catch {
      try await pool.shutdownGracefully()
      if error is CancellationError { return }
      throw error
    }
    try await pool.shutdownGracefully()
  }

  private func acquireLock() throws -> Int32 {
    let path = repository.queue.path + ".fingerprint.lock"
    let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard descriptor >= 0 else { throw DispatcherError.lockUnavailable }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      close(descriptor)
      throw DispatcherError.lockUnavailable
    }
    return descriptor
  }

  private func drain(pool: NIOThreadPool) async throws {
    let catalog = ArtifactCatalog(repository: repository, storage: storage, dispatcher: self)
    let worker = StructuralFingerprintWorker(pool: pool, publisher: storage)
    // Drain on startup even if no notification survived the previous process.
    wakeup.continuation.yield()
    for await _ in wakeup.stream {
      while let job = try await repository.nextRequest() {
        try Task.checkCancellation()
        try await runJob(job, catalog: catalog, worker: worker)
      }
    }
  }

  private func runJob(
    _ job: FingerprintJob, catalog: ArtifactCatalog, worker: StructuralFingerprintWorker
  ) async throws {
    // Install the handle before claiming. A cancellation racing this assignment
    // either stops the task or makes the subsequent claim fail.
    let task = Task {
      _ = try await catalog.runFingerprintJob(job, using: worker, requeueOnShutdown: true)
    }
    active = (job.id, task)
    defer { active = nil }
    do {
      try await withTaskCancellationHandler {
        try await task.value
      } onCancel: {
        task.cancel()
      }
    } catch {
      try Task.checkCancellation()
      let status = try await repository.job(job.id).status
      if status == .cancelled {
        if case .generate = job.operation { await discardCancelledReference(job.id) }
        return
      }
      // A database failure that leaves a claim running must reach the supervisor.
      if status.isActive { throw error }
      logger.warning("Fingerprint job \(job.id.rawValue) ended with an error")
    }
  }

  private func discardCancelledReference(_ job: FingerprintJobID) async {
    do {
      try await storage.discardFingerprint(job: job)
    } catch {
      logger.warning("Could not remove the unpublished reference for cancelled job \(job.rawValue)")
    }
  }
}

enum DispatcherError: Error {
  case lockUnavailable
}
