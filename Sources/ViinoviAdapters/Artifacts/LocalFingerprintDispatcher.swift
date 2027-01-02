import Foundation
import Logging
import NIOPosix
import ServiceLifecycle
import ViinoviCore

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// SQLite owns the backlog. Notifications only wake the single consumer, so
/// repeated submissions and a crash between commit and notification are harmless.
///
/// This dispatcher processes jobs one at a time in submission order. It holds an exclusive
/// advisory lock beside the catalog so only one process recovers abandoned claims and drains
/// the queue. Each job is executed through `ArtifactCatalog` with the structural fingerprint
/// worker, using a single-thread pool for native engine work.
package actor LocalFingerprintDispatcher: FingerprintDispatcher, Service {
  /// The durable repository that owns the job queue and all job state transitions.
  let repository: SQLiteArtifactRepository
  /// The storage connector used to publish and discard fingerprint references.
  let storage: S3ArtifactStorage
  /// Coalescing wakeup notifications for the single drain loop.
  ///
  /// Buffering only the newest event collapses repeated submissions into one drain.
  private let wakeup = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
  /// Logger for background cleanup and job failures that do not stop the service.
  private let logger = Logger(label: "viinovi.fingerprints")
  /// The currently executing job and its task, or `nil` when the dispatcher is idle.
  private var active: (id: FingerprintJobID, task: Task<Void, Error>)?

  /// Creates a dispatcher backed by the given repository and storage connector.
  ///
  /// No work starts until `run()` is called.
  ///
  /// - Parameters:
  ///   - repository: The durable repository owning the fingerprint job queue.
  ///   - storage: The storage connector for publishing fingerprint references.
  package init(repository: SQLiteArtifactRepository, storage: S3ArtifactStorage) {
    self.repository = repository
    self.storage = storage
  }

  /// Signals the drain loop that a committed job may be queued.
  ///
  /// The envelope is not buffered in memory because SQLite is authoritative: the loop always
  /// reads the next queued request from the repository. Submission is therefore idempotent
  /// and safe to repeat or replay after an ambiguous failure. A coalesced or lost wakeup
  /// cannot lose work because `drain(pool:)` yields one notification at startup.
  ///
  /// - Parameter job: The committed job whose arrival should wake the consumer.
  package func submit(_ job: FingerprintJob) {
    wakeup.continuation.yield()
  }

  /// Cancels the running task when it belongs to the given job.
  ///
  /// The repository has already durably recorded the cancellation, so a queued job needs no
  /// signal and an idle dispatcher or a different active job is ignored. Cancelling the
  /// task interrupts storage transfers, signals the native cancellation token and lets
  /// `runJob(_:catalog:worker:)` requeue or clean up as appropriate.
  ///
  /// - Parameter id: The identifier of the job whose live worker task should be cancelled.
  package func cancel(_ id: FingerprintJobID) {
    guard let active, active.id == id else { return }
    active.task.cancel()
  }

  /// Runs the exclusive worker loop until graceful shutdown or a fatal error.
  ///
  /// Acquires the catalog's fingerprint lock, recovers claims left behind by a crashed
  /// process and drains queued jobs until cancellation. Graceful shutdown cancels the
  /// in-flight job, whose request is requeued for the next owner. The lock descriptor stays
  /// open for the lifetime of the loop and the operating system releases it on process exit,
  /// including a crash. The thread pool is shut down on every exit path.
  ///
  /// - Throws: `DispatcherError.lockUnavailable` when another dispatcher owns the lock,
  ///   repository errors while recovering or reading jobs, or execution errors that indicate
  ///   an active claim could not be settled. Graceful cancellation returns normally.
  package func run() async throws {
    // A second server must not recover a live worker's claims. The OS releases
    // this advisory lock when the owner exits, including on a process crash.
    let descriptor = try repository.acquireLock("fingerprint")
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

  /// Drains queued fingerprint requests until cancellation or a fatal error.
  ///
  /// Builds the catalog and structural worker shared by every job, then yields one wakeup
  /// so requests committed before startup are processed even when no notification survived
  /// the previous process. Each wakeup drains the repository in submission order, one job
  /// at a time, checking cancellation before starting the next request.
  ///
  /// - Parameter pool: The single-thread pool used for native fingerprint engine work.
  /// - Throws: Repository read errors, `CancellationError` during shutdown, or errors
  ///   propagated from `runJob(_:catalog:worker:)`.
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

  /// Claims and executes one queued job while keeping its task reachable for cancellation.
  ///
  /// Starts an unstructured task and installs its handle before the task claims the job, so
  /// a cancellation racing the assignment either stops the task or makes the subsequent
  /// claim fail. On error, a dispatcher-wide cancellation is rethrown to unwind shutdown
  /// and requeue the request. A durably cancelled job is not an error: a cancelled
  /// generation's unpublished reference is removed best effort and the loop continues. If
  /// the repository still reports an active claim, the error is rethrown so the failure
  /// reaches the service supervisor; otherwise the job already has a terminal outcome and
  /// the error is only logged.
  ///
  /// - Parameters:
  ///   - job: The next queued request read from the repository, which the catalog claims.
  ///   - catalog: The catalog coordinating claims, execution and durable outcomes.
  ///   - worker: The structural worker that generates and compares fingerprint files.
  /// - Throws: `CancellationError` during shutdown, repository errors while reading the job
  ///   status, or the original execution error when the job's claim remains active.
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

  /// Removes the job-scoped fingerprint reference left by a cancelled generation.
  ///
  /// A cancelled generation may have reached storage before its transfer was interrupted.
  /// Only the job-specific object version is eligible, and removal is best effort: a
  /// cleanup failure is logged and does not affect cancellation or later jobs.
  ///
  /// - Parameter job: The identifier of the cancelled generation whose reference is removed.
  private func discardCancelledReference(_ job: FingerprintJobID) async {
    do {
      try await storage.discardFingerprint(job: job)
    } catch {
      logger.warning("Could not remove the unpublished reference for cancelled job \(job.rawValue)")
    }
  }
}

/// Errors thrown while starting the local fingerprint dispatcher.
enum DispatcherError: Error {
  /// The exclusive advisory lock beside the catalog could not be opened or acquired,
  /// typically because another dispatcher already owns it.
  case lockUnavailable
}

extension SQLiteArtifactRepository {
  /// Opens and exclusively locks the advisory lock file beside the SQLite catalog.
  ///
  /// Creates the file with owner-only permissions, refuses to follow symlinks and sets
  /// close-on-exec. The lock is non-blocking, so a second dispatcher fails immediately
  /// instead of waiting. The returned descriptor must stay open to hold the lock; closing it
  /// or process exit releases the lock.
  ///
  /// - Returns: An open file descriptor holding the exclusive `flock` lock.
  /// - Throws: `DispatcherError.lockUnavailable` when the file cannot be opened or the lock
  ///   is already held.
  func acquireLock(_ suffix: String) throws -> Int32 {
    let path = queue.path + ".\(suffix).lock"
    let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard descriptor >= 0 else { throw DispatcherError.lockUnavailable }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      close(descriptor)
      throw DispatcherError.lockUnavailable
    }
    return descriptor
  }

}
