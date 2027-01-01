import Foundation
import Testing

@testable import ViinoviAdapters
@testable import ViinoviCore

@Suite("Fingerprint verification")
struct FingerprintVerificationTests {
  @Test func concurrentRequestsCoalesceActiveIntent() async throws {
    let dispatcher = RecordingDispatcher()
    let catalog = try makeCatalog(dispatcher: dispatcher)
    let id = try await catalog.register(registration())
    async let first = catalog.fingerprint(id)
    async let second = catalog.fingerprint(id)
    let (left, right) = try await (first, second)
    #expect(left == right)
    #expect(await dispatcher.submissions.map(\.id) == [left])
    #expect(try await catalog.repository.queuedRequests().map(\.id) == [left])
  }

  @Test func failedSubmissionCanReplaySameRequest() async throws {
    let dispatcher = RecordingDispatcher()
    let catalog = try makeCatalog(dispatcher: dispatcher)
    let id = try await catalog.register(registration())
    await dispatcher.setFailure(true)
    await #expect(throws: TestFailure.unavailable) { try await catalog.verify(id) }
    let queued = try await catalog.repository.queuedRequests()
    let job = try #require(queued.first)
    #expect(try await catalog.inspect(id).integrity == .unverified)
    await dispatcher.setFailure(false)
    try await dispatcher.replayQueued(from: catalog.repository)
    #expect(await dispatcher.submissions == [job])
    let result = try await catalog.runSubmittedJob(job.id, using: RecordingWorker())
    #expect(result.status == .matched)
  }

  @Test func rejectsAlteredWorkerInputsBeforeDownload() async throws {
    let storage = RecordingStorage()
    let catalog = try makeCatalog(storage: storage)
    let id = try await catalog.register(registration())
    let jobID = try await catalog.verify(id)
    let job = try await catalog.repository.job(jobID)
    let altered = FingerprintJob(
      id: job.id, artifact: job.artifact, operation: job.operation,
      storageChecksum: digest(content, algorithm: "other"), createdAt: job.createdAt
    )
    await #expect(throws: ArtifactCatalogError.jobSuperseded(jobID)) {
      try await catalog.runFingerprintJob(altered, using: RecordingWorker())
    }
    #expect(await storage.downloads.isEmpty)
    #expect(try await catalog.repository.job(jobID).status == .queued)
  }

  @Test func absentChecksumPermitsVerifiedFingerprint() async throws {
    let storage = RecordingStorage()
    let worker = RecordingWorker()
    let catalog = try makeCatalog(storage: storage)
    let id = try await catalog.register(registration())
    #expect(try await catalog.checksum(id) == .unavailable)
    let job = try await catalog.verify(id)
    #expect(try await catalog.fingerprint(id) == job)
    #expect(try await catalog.repository.queuedRequests().map(\.id) == [job])
    let result = try await catalog.runSubmittedJob(job, using: worker)
    #expect(result.status == .matched)
    #expect(await worker.calls == 1)
    #expect(await storage.downloads == [artifactLocation, referenceLocation])
    let record = try await catalog.inspect(id)
    guard case .verified(let verifiedJob, _) = record.integrity else {
      Issue.record("Expected verification")
      return
    }
    #expect(verifiedJob == job)
    #expect(record.fingerprint == reference)
    #expect(try await catalog.repository.queuedRequests().isEmpty)
    await #expect(throws: ArtifactCatalogError.jobNotQueued(job)) {
      try await catalog.runSubmittedJob(job, using: worker)
    }
  }

  @Test func fingerprintMismatchPreservesReferenceAndInvalidates() async throws {
    let catalog = try makeCatalog(storage: RecordingStorage())
    let id = try await catalog.register(registration())
    let job = try await catalog.fingerprint(id)
    let worker = RecordingWorker(.mismatched(detail: "different tree root"))
    let result = try await catalog.runSubmittedJob(job, using: worker)
    #expect(result.status == .mismatched(detail: "different tree root"))
    let record = try await catalog.inspect(id)
    #expect(record.fingerprint == reference)
    guard case .invalidated(let reason, _) = record.integrity else {
      Issue.record("Expected invalidation")
      return
    }
    #expect(reason == .fingerprintMismatch(job: job, detail: "different tree root"))
    await #expect(throws: ArtifactCatalogError.invalidated(id)) {
      try await catalog.fingerprint(id)
    }
  }

  @Test func transferMismatchDoesNotFingerprintOrInvalidate() async throws {
    let storage = RecordingStorage()
    let worker = RecordingWorker()
    let catalog = try makeCatalog(storage: storage)
    let id = try await catalog.register(registration())
    let job = try await catalog.fingerprint(id)
    await storage.replaceArtifact(with: Data([9, 9, 9]))
    await #expect(throws: ArtifactCatalogError.transferMismatch) {
      try await catalog.runSubmittedJob(job, using: worker)
    }
    #expect(await worker.calls == 0)
    #expect(await storage.downloads == [artifactLocation])
    let record = try await catalog.inspect(id)
    #expect(record.integrity == .unverified)
    #expect(
      record.observations.contains {
        if case .transferRejected = $0 { return true }
        return false
      })
    let status = try await catalog.repository.job(job).status
    guard case .failed = status else {
      Issue.record("Expected operational failure")
      return
    }
    #expect(try await catalog.fingerprint(id) != job)
  }

  @Test func corruptedReferenceIsNotArtifactMismatch() async throws {
    let storage = RecordingStorage()
    let worker = RecordingWorker()
    await storage.replaceReference(with: Data([0, 0]))
    let catalog = try makeCatalog(storage: storage)
    let id = try await catalog.register(registration())
    let job = try await catalog.fingerprint(id)
    await #expect(throws: ArtifactCatalogError.referenceTransferMismatch) {
      try await catalog.runSubmittedJob(job, using: worker)
    }
    #expect(await worker.calls == 0)
    #expect(try await catalog.inspect(id).integrity == .unverified)
  }

  @Test func metadataMismatchAfterSchedulingStillBlocksWorker() async throws {
    let storage = RecordingStorage(checksum: blob.digest)
    let worker = RecordingWorker()
    let catalog = try makeCatalog(storage: storage)
    let id = try await catalog.register(registration())
    let job = try await catalog.fingerprint(id)
    await storage.setChecksum(digest(Data([0])))
    await #expect(throws: ArtifactCatalogError.checksumMismatch(id)) {
      try await catalog.runSubmittedJob(job, using: worker)
    }
    #expect(await worker.calls == 0)
    #expect(await storage.downloads.isEmpty)
    #expect(try await catalog.repository.job(job).status == .superseded)
  }

  @Test func operationalFailureAndInconclusiveResultPreservePriorVerification() async throws {
    let catalog = try makeCatalog(storage: RecordingStorage())
    let id = try await catalog.register(registration())
    let matched = try await catalog.fingerprint(id)
    _ = try await catalog.runSubmittedJob(matched, using: RecordingWorker())
    let prior = try await catalog.inspect(id).integrity
    let incompatible = try await catalog.fingerprint(id)
    let result = try await catalog.runSubmittedJob(
      incompatible, using: RecordingWorker(.inconclusive(reason: "schema"))
    )
    #expect(result.status == .inconclusive(reason: "schema"))
    let failed = try await catalog.fingerprint(id)
    await #expect(throws: TestFailure.unavailable) {
      try await catalog.runSubmittedJob(failed, using: RecordingWorker(fails: true))
    }
    #expect(try await catalog.inspect(id).integrity == prior)
  }

  @Test func lateWorkerCannotReviveQuarantinedArtifact() async throws {
    let catalog = try makeCatalog(storage: RecordingStorage())
    let id = try await catalog.register(registration())
    let job = try await catalog.fingerprint(id)
    await #expect(throws: ArtifactCatalogError.jobSuperseded(job)) {
      try await catalog.runSubmittedJob(
        job, using: InvalidatingWorker(catalog: catalog, artifactID: id)
      )
    }
    #expect(try await catalog.repository.job(job).status == .superseded)
    #expect(try await catalog.inspect(id).integrity.isInvalidated)
  }

  @Test func cancellationRevokesClaimAndPreservesPriorVerification() async throws {
    let catalog = try makeCatalog()
    let id = try await catalog.register(registration())
    let verified = try await catalog.verify(id)
    _ = try await catalog.runSubmittedJob(verified, using: RecordingWorker())
    let original = try await catalog.inspect(id)
    await #expect(throws: ArtifactCatalogError.jobAlreadyFinished(verified)) {
      try await catalog.cancelFingerprintJob(verified)
    }
    let job = try await catalog.verify(id)
    let claim = try await catalog.repository.claim(catalog.repository.job(job))
    try await catalog.cancelFingerprintJob(job)
    let cancelled = try await catalog.repository.job(job)
    #expect(cancelled.status == .cancelled)
    #expect(cancelled.finishedAt != nil)
    #expect(try await catalog.repository.runningClaim(for: job) == nil)
    #expect(try await catalog.repository.queuedRequests().isEmpty)
    try await catalog.cancelFingerprintJob(job)
    #expect(try await catalog.repository.job(job) == cancelled)
    await #expect(throws: ArtifactCatalogError.jobSuperseded(job)) {
      try await catalog.repository.finish(claim, status: .mismatched(detail: "late"))
    }
    await #expect(throws: ArtifactCatalogError.jobSuperseded(job)) {
      try await catalog.repository.requeueInterrupted(claim)
    }
    let retained = try await catalog.inspect(id)
    #expect(retained.integrity == original.integrity)
    #expect(retained.fingerprint == original.fingerprint)
    #expect(try await catalog.verify(id) != job)
  }

  @Test func cancellationRemainsAnOperationalOutcome() async throws {
    let catalog = try makeCatalog(storage: RecordingStorage())
    let id = try await catalog.register(registration())
    let job = try await catalog.fingerprint(id)
    await #expect(throws: CancellationError.self) {
      try await Task { try await catalog.runSubmittedJob(job, using: CancellingWorker()) }.value
    }
    #expect(try await catalog.repository.job(job).status == .cancelled)
    #expect(try await catalog.inspect(id).integrity == .unverified)
  }

  @Test func pinnedRevisionAndStorageFailure() async throws {
    let storage = RecordingStorage()
    let catalog = try makeCatalog(storage: storage)
    let id = try await catalog.register(registration())
    await storage.setMetadataLocation(referenceLocation)
    await #expect(throws: ArtifactCatalogError.storageLocationMismatch) {
      try await catalog.checksum(id)
    }
    await storage.setMetadataLocation(artifactLocation)
    await storage.setDownloadLocation(referenceLocation)
    await #expect(throws: ArtifactCatalogError.storageLocationMismatch) {
      try await catalog.fetch(id)
    }
    await storage.setMetadataFailure()
    await #expect(throws: TestFailure.unavailable) {
      try await catalog.fingerprint(id)
    }
    #expect(try await catalog.inspect(id).integrity == .unverified)
  }
}
