import Foundation

/// Coordinates immutable registrations, pinned storage and fingerprint verification.
/// The repository rechecks preconditions at each write after asynchronous work.
package struct ArtifactCatalog: Sendable {
  /// Persistence boundary for registrations, references, integrity and verification jobs.
  package let repository: any ArtifactRepository
  /// Connector for pinned metadata reads and streaming immutable object downloads.
  let storage: any ArtifactStorage
  /// Transport for committed fingerprint requests and cancellation signals.
  let dispatcher: any FingerprintDispatcher

  /// Commits an already published immutable object as a new registration.
  ///
  /// The registration is validated locally before the repository allocates a new logical ID.
  /// No remote write occurs, and the new registration starts `.unverified`.
  ///
  /// - Parameter registration: The pinned blob, optional descriptive name, expected storage
  ///   checksum and optional initial fingerprint reference to record.
  /// - Returns: The new logical identifier for this registration.
  /// - Throws: `ArtifactCatalogError.invalidRegistration` when the registration violates
  ///   structural or binding invariants or its location is retired, plus repository errors.
  func register(_ registration: ArtifactRegistration) async throws -> ArtifactID {
    guard registration.isValid else { throw ArtifactCatalogError.invalidRegistration }
    return try await repository.register(registration)
  }

  /// Returns the registration, its integrity and its full observation history.
  ///
  /// Inspection works even after invalidation so callers can examine the quarantine evidence.
  ///
  /// - Parameter id: The logical identifier of the registration to inspect.
  /// - Returns: A snapshot of the registration with its loaded observation history.
  /// - Throws: `ArtifactCatalogError.unknownArtifact(_:)` or repository state errors.
  package func inspect(_ id: ArtifactID) async throws -> ArtifactRecord {
    try await repository.inspect(id)
  }

  /// Resolves a usable registration to its pinned address and exact content identity.
  ///
  /// This performs no network access and does not establish that the content is trustworthy;
  /// it only rejects unknown or quarantined registrations.
  ///
  /// - Parameter id: The logical identifier of the registration to resolve.
  /// - Returns: A handle carrying the registration ID and immutable blob identity.
  /// - Throws: `ArtifactCatalogError.unknownArtifact(_:)` or `.invalidated(_:)`.
  func resolve(_ id: ArtifactID) async throws -> ArtifactHandle {
    try await usableArtifact(id).handle
  }

  /// Attaches an explicit first fingerprint reference to a usable registration.
  ///
  /// Attachment is one-time and does not mark the registration verified. The repository
  /// rejects an invalidated registration, a registration with an active job, an existing
  /// reference or a reference that is invalid or not bound to the artifact digest.
  ///
  /// - Parameters:
  ///   - reference: The immutable fingerprint reference to bind.
  ///   - id: The logical identifier of the registration.
  /// - Throws: `ArtifactCatalogError.invalidated(_:)`, `.generationInProgress(_:)`,
  ///   `.referenceAlreadyAttached(_:)`, `.invalidReference` or repository state errors.
  func attachFingerprint(_ reference: FingerprintReference, to id: ArtifactID) async throws {
    try await repository.attachFingerprint(reference, to: id)
  }

  /// Quarantines one or more registrations using the supplied evidence.
  ///
  /// A checksum or manual quarantine retires the pinned location from reuse and invalidates
  /// every registration sharing it. A fingerprint mismatch applies only to the named
  /// registration. Active jobs are superseded, bytes and references are preserved, and the
  /// first invalidation reason is kept; repeating the call is a no-op.
  ///
  /// - Parameters:
  ///   - id: The logical identifier of the registration to quarantine.
  ///   - reason: The evidence justifying quarantine.
  /// - Throws: `ArtifactCatalogError.unknownArtifact(_:)` or repository state errors.
  func invalidate(_ id: ArtifactID, reason: ArtifactInvalidation) async throws {
    try await repository.invalidate(id, reason: reason)
  }

  /// Compare pinned metadata before downloading or creating a verification request.
  ///
  /// Reads metadata at the pinned location and records the result as a checksum observation.
  /// A comparable mismatch quarantines the registration; this method returns the result
  /// instead of throwing it and never starts a fingerprint job.
  ///
  /// - Parameter id: The logical identifier of the registration to check.
  /// - Returns: Whether the comparable checksum matched, was unavailable or mismatched.
  /// - Throws: `ArtifactCatalogError.invalidated(_:)`, `.storageLocationMismatch`,
  ///   `.invalidStorageChecksum`, storage errors, `CancellationError` or repository errors.
  package func checksum(_ id: ArtifactID) async throws -> ChecksumVerification {
    let record = try await usableArtifact(id)
    return try await checkMetadata(record)
  }

  /// Reads the pinned metadata checksum and persists the observation for the record.
  ///
  /// The comparison is recorded with no fingerprint request, so a mismatch quarantines but
  /// never creates a job.
  ///
  /// - Parameter record: The registration whose pinned metadata should be checked.
  /// - Returns: The checksum comparison result.
  /// - Throws: Storage errors, `ArtifactCatalogError.storageLocationMismatch`,
  ///   `.invalidStorageChecksum` or repository errors.
  private func checkMetadata(_ record: ArtifactRecord) async throws -> ChecksumVerification {
    let result = try await metadataChecksum(for: record)
    _ = try await repository.recordChecksum(result, for: record.id, request: nil)
    return result
  }

  /// Compares storage metadata for the record's pinned blob without persisting evidence.
  ///
  /// - Parameter record: The registration whose pinned metadata should be read.
  /// - Returns: The comparison between the observed checksum and a comparable expected digest.
  /// - Throws: `ArtifactCatalogError.storageLocationMismatch` if storage answers for another
  ///   location, `.invalidStorageChecksum` if a provided checksum is malformed, storage errors
  ///   or `CancellationError`.
  private func metadataChecksum(for record: ArtifactRecord) async throws -> ChecksumVerification {
    let metadata = try await storage.metadata(for: record.registration.blob.location)
    try Task.checkCancellation()
    guard metadata.location == record.registration.blob.location else {
      throw ArtifactCatalogError.storageLocationMismatch
    }
    guard metadata.checksum?.isValid != false else {
      throw ArtifactCatalogError.invalidStorageChecksum
    }
    return checksumResult(for: record.registration, actual: metadata.checksum)
  }

  /// Downloads a non-invalidated artifact to a private staging directory, after the
  /// cheap gate. Verify the observed exact byte digest and size before returning it.
  /// A transfer failure aborts this operation but does not condemn the stored copy.
  /// The caller owns the returned staging directory and must discard it.
  ///
  /// A metadata mismatch records evidence and throws `.checksumMismatch(_:)` before staging.
  /// A failed transfer records `.transferRejected` and throws `.transferMismatch`. The
  /// registration is rechecked for invalidation and cancellation after staging, and the
  /// staging directory is discarded if that check fails.
  ///
  /// - Parameter id: The logical identifier of the registration to fetch.
  /// - Returns: A private staging directory holding the verified payload; the caller must
  ///   discard it when finished.
  /// - Throws: `ArtifactCatalogError.invalidated(_:)`, `.checksumMismatch(_:)`,
  ///   `.transferMismatch`, storage or file-system errors, `CancellationError` or repository
  ///   errors.
  package func fetch(_ id: ArtifactID) async throws -> StagedArtifact {
    let record = try await usableArtifact(id)
    if case .mismatched = try await checkMetadata(record) {
      throw ArtifactCatalogError.checksumMismatch(id)
    }
    let staged: StagedArtifact
    do {
      staged = try await stage(
        record.registration.blob, storageChecksum: record.registration.storageChecksum
      )
    } catch ArtifactCatalogError.transferMismatch {
      try await repository.recordTransferRejection(id)
      throw ArtifactCatalogError.transferMismatch
    }
    do {
      _ = try await usableArtifact(id)
      try Task.checkCancellation()
      return staged
    } catch {
      discardTemporary(staged)
      throw error
    }
  }

  /// Generate the first reference explicitly. A verification never creates or
  /// replaces a reference, and generation alone cannot establish verified trust.
  ///
  /// The profile must be structurally valid, the registration must be usable and no reference
  /// may be attached yet. The request passes the metadata gate before a durable job is
  /// created; a concurrent request for the same operation reuses the active job ID.
  ///
  /// - Parameters:
  ///   - id: The logical identifier of the registration to fingerprint.
  ///   - profile: The format, comparison mode and schema version to use.
  /// - Returns: The ID of the committed fingerprint job.
  /// - Throws: `ArtifactCatalogError.unsupportedProfile`, `.invalidated(_:)`,
  ///   `.referenceAlreadyAttached(_:)`, `.generationInProgress(_:)`, `.checksumMismatch(_:)`,
  ///   storage errors or dispatcher submission errors.
  package func generateFingerprint(
    _ id: ArtifactID, profile: FingerprintProfile
  ) async throws -> FingerprintJobID {
    guard profile.isValid else { throw ArtifactCatalogError.unsupportedProfile }
    let record = try await usableArtifact(id)
    guard record.fingerprint == nil else { throw ArtifactCatalogError.referenceAlreadyAttached(id) }
    return try await submit(.generate(profile), for: record)
  }

  /// Requests verification of a usable registration against its attached reference.
  ///
  /// The request passes the metadata gate and is committed before dispatch. A concurrent
  /// verification request reuses the active job ID.
  ///
  /// - Parameter id: The logical identifier of the registration to verify.
  /// - Returns: The ID of the committed verification job.
  /// - Throws: `ArtifactCatalogError.missingReference(_:)` when no reference is attached,
  ///   `.invalidated(_:)`, `.generationInProgress(_:)`, `.checksumMismatch(_:)`, storage
  ///   errors or dispatcher submission errors.
  func fingerprint(_ id: ArtifactID) async throws -> FingerprintJobID {
    let record = try await usableArtifact(id)
    guard record.fingerprint != nil else { throw ArtifactCatalogError.missingReference(id) }
    return try await submit(.verify, for: record)
  }

  /// Runs the metadata gate, commits a fingerprint request and dispatches new jobs.
  ///
  /// The repository records the checksum observation and atomically creates or reuses the
  /// active request. A checksum mismatch quarantines the registration and yields no request.
  /// Only a newly created job is submitted to the dispatcher; its request remains durable even
  /// if submission fails.
  ///
  /// - Parameters:
  ///   - operation: The generate or verify operation to request.
  ///   - record: The usable registration snapshot to submit.
  /// - Returns: The ID of the existing or newly created job.
  /// - Throws: `ArtifactCatalogError.checksumMismatch(_:)` on mismatch, repository errors or
  ///   dispatcher submission errors.
  private func submit(
    _ operation: FingerprintRequest, for record: ArtifactRecord
  ) async throws -> FingerprintJobID {
    let result = try await metadataChecksum(for: record)
    guard
      let request = try await repository.recordChecksum(
        result, for: record.id, request: operation
      )
    else { throw ArtifactCatalogError.checksumMismatch(record.id) }
    switch request {
    case .existing(let id):
      return id
    case .created(let job):
      try await dispatcher.submit(job)
      return job.id
    }
  }

  /// Requests verification of a usable registration against its attached reference.
  ///
  /// This is an alias for `fingerprint(_:)` with identical preconditions and effects.
  ///
  /// - Parameter id: The logical identifier of the registration to verify.
  /// - Returns: The ID of the committed verification job.
  /// - Throws: The same errors as `fingerprint(_:)`.
  package func verify(_ id: ArtifactID) async throws -> FingerprintJobID {
    try await fingerprint(id)
  }

  /// The durable transition wins or loses atomically against a worker's verdict.
  /// Only signal the worker after the transaction has committed.
  ///
  /// A queued or running job is marked cancelled and any active claim is cleared in one
  /// transaction; cancelling an already cancelled job is a no-op. If another terminal outcome
  /// committed first, the call fails and preserves that outcome. The dispatcher is signalled
  /// only after the durable transition commits.
  ///
  /// - Parameter id: The identifier of the fingerprint job to cancel.
  /// - Throws: `ArtifactCatalogError.unknownJob(_:)`, `.jobAlreadyFinished(_:)` or repository
  ///   state errors.
  package func cancelFingerprintJob(_ id: FingerprintJobID) async throws {
    try await repository.cancel(id)
    await dispatcher.cancel(id)
  }

  /// Worker entry point. Redelivery must claim the exact envelope before any I/O.
  ///
  /// The worker must conform to `FingerprintGenerator` for generate jobs. On success the
  /// claimed job is finished atomically, attaching a generated reference or updating integrity
  /// for matched and mismatched comparisons. On failure the claim records a failed or
  /// cancelled status unless the claim was revoked, and the original error is rethrown.
  ///
  /// - Parameters:
  ///   - job: The exact job envelope to claim. Redelivery must match the stored request.
  ///   - worker: The comparison engine, or a generator for generation jobs.
  ///   - requeueOnShutdown: When `true` and the task is cancelled, return an interrupted claim
  ///     to the queue for recovery instead of recording a terminal failure.
  /// - Returns: The job with its committed terminal status.
  /// - Throws: Claim errors such as `.jobNotQueued(_:)` or `.jobSuperseded(_:)`, execution,
  ///   storage or repository errors, or `CancellationError` after requeuing on shutdown.
  package func runFingerprintJob(
    _ job: FingerprintJob, using worker: any FingerprintWorker, requeueOnShutdown: Bool = false
  ) async throws -> FingerprintJob {
    let claim = try await repository.claim(job)
    let status: FingerprintJobStatus
    do {
      status = try await execute(claim, using: worker)
      try Task.checkCancellation()
    } catch {
      if requeueOnShutdown && Task.isCancelled {
        // The service is stopping. Preserve the durable request for the next run.
        do {
          try await Task { try await repository.requeueInterrupted(claim) }.value
        } catch ArtifactCatalogError.jobSuperseded {
          // Invalidation won the race.
        }
        throw CancellationError()
      }
      let failure: FingerprintJobStatus =
        error is CancellationError ? .cancelled : .failed(reason: String(describing: error))
      do {
        _ = try await repository.finish(claim, status: failure)
      } catch ArtifactCatalogError.jobSuperseded {
        // Invalidation or recovery already revoked this execution.
      }
      throw error
    }
    return try await repository.finish(claim, status: status)
  }

  /// Compares an observed provider checksum with the registration's expected whole-object
  /// digest.
  ///
  /// The expected digest prefers the storage checksum captured at import and falls back to the
  /// exact content digest, but only when the algorithms match. A missing observation or no
  /// comparable expected digest yields `.unavailable`.
  ///
  /// - Parameters:
  ///   - registration: The registration providing the expected digests.
  ///   - actual: The checksum observed from storage metadata, or `nil` when none was provided.
  /// - Returns: The matched, unavailable or mismatched verification result.
  private func checksumResult(
    for registration: ArtifactRegistration, actual: ArtifactDigest?
  ) -> ChecksumVerification {
    guard let actual else { return .unavailable }
    // When possible compare the provider checksum captured at import; otherwise
    // compare with exact content identity only if its algorithm is the same.
    let expected = [registration.storageChecksum, registration.blob.digest]
      .compactMap { $0 }
      .first { $0.algorithm == actual.algorithm }
    guard let expected else { return .unavailable }
    return expected == actual ? .matched(actual) : .mismatched(expected: expected, actual: actual)
  }

  /// Downloads a blob to a private staged file and verifies the observed exact bytes.
  ///
  /// Creates a private temporary directory and asks storage to stream the pinned blob there,
  /// computing the requested digest and optional checksum. Verifies the returned location,
  /// regular-file status, exact length, observed digest, byte count and expected checksum.
  /// The staging directory is removed on any failure.
  ///
  /// - Parameters:
  ///   - blob: The pinned blob identity to download and verify.
  ///   - storageChecksum: An optional expected whole-object checksum from the provider.
  /// - Returns: The staged payload with its owned directory.
  /// - Throws: `ArtifactCatalogError.storageLocationMismatch` for a different receipt location,
  ///   `.transferMismatch` for any failed content or size check, storage errors,
  ///   `CancellationError` or file-system errors.
  package func stage(
    _ blob: ArtifactBlob, storageChecksum: ArtifactDigest?
  ) async throws -> StagedArtifact {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("viinovi-artifact-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
    )
    let staged = StagedArtifact(
      fileURL: directory.appendingPathComponent("payload"), directory: directory
    )
    do {
      let receipt = try await storage.download(
        blob.location, to: staged.fileURL,
        digestAlgorithm: blob.digest.algorithm, checksumAlgorithm: storageChecksum?.algorithm
      )
      try Task.checkCancellation()
      guard receipt.location == blob.location else {
        throw ArtifactCatalogError.storageLocationMismatch
      }
      let file = try staged.fileURL.resourceValues(forKeys: [
        .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
      ])
      guard file.isRegularFile == true, file.isSymbolicLink != true,
        let size = file.fileSize, size >= 0, UInt64(size) == blob.byteCount,
        receipt.digest == blob.digest, receipt.byteCount == blob.byteCount,
        storageChecksum == nil || receipt.storageChecksum == storageChecksum
      else {
        throw ArtifactCatalogError.transferMismatch
      }
      return staged
    } catch {
      discardTemporary(staged)
      throw error
    }
  }

  /// Removes a staging directory on a best-effort basis.
  ///
  /// Cleanup failures are ignored because temporary staging is not a catalog object and must
  /// not change the operation's durable verdict.
  ///
  /// - Parameter staged: The staged payload whose directory should be removed.
  private func discardTemporary(_ staged: StagedArtifact) {
    // Best effort on failure paths. The staging directory never constitutes a catalog object.
    do {
      try staged.discard()
    } catch {
      // The catalog verdict is independent of temporary-file cleanup.
    }
  }

  /// Loads a registration and rejects it if its integrity is invalidated.
  ///
  /// - Parameter id: The logical identifier of the registration to load.
  /// - Returns: The usable registration record.
  /// - Throws: `ArtifactCatalogError.unknownArtifact(_:)`, `.invalidated(_:)` or repository
  ///   state errors.
  private func usableArtifact(_ id: ArtifactID) async throws -> ArtifactRecord {
    let record = try await repository.artifact(id)
    guard !record.integrity.isInvalidated else { throw ArtifactCatalogError.invalidated(id) }
    return record
  }

  /// Executes a claimed job against a freshly staged artifact.
  ///
  /// Fetches the pinned artifact through the metadata gate, rechecks the claim after staging,
  /// then either generates and validates a reference or compares the artifact with its staged
  /// reference. The staged artifact is discarded on all paths.
  ///
  /// - Parameters:
  ///   - claim: The current worker claim identifying the job and execution token.
  ///   - worker: The fingerprint worker, which must also generate for `.generate` jobs.
  /// - Returns: The terminal job status to commit.
  /// - Throws: Fetch or staging errors, `ArtifactCatalogError.jobSuperseded(_:)`,
  ///   `.unsupportedProfile`, `.invalidReference` or worker errors.
  private func execute(
    _ claim: FingerprintClaim, using worker: any FingerprintWorker
  ) async throws -> FingerprintJobStatus {
    let job = claim.job
    let artifact = try await fetch(job.artifact.id)
    defer { discardTemporary(artifact) }
    try await repository.requireCurrent(claim)
    switch job.operation {
    case .generate(let profile):
      guard let generator = worker as? any FingerprintGenerator else {
        throw ArtifactCatalogError.unsupportedProfile
      }
      let reference = try await generator.generate(
        artifact: artifact.fileURL, digest: job.artifact.blob.digest, profile: profile, job: job.id
      )
      guard reference.isValid, reference.profile == profile,
        reference.artifactDigest == job.artifact.blob.digest
      else { throw ArtifactCatalogError.invalidReference }
      return .generated(reference)
    case .verify(let expected):
      return try await compare(artifact, expected: expected, claim: claim, using: worker)
    }
  }

  /// Stages the saved reference and compares it with the staged artifact.
  ///
  /// The reference blob is downloaded and checked with the same exact transfer rules; a
  /// transfer failure is reported as `.referenceTransferMismatch` and is not evidence that the
  /// artifact differs. The claim is rechecked after staging the reference and the reference is
  /// discarded on all paths.
  ///
  /// - Parameters:
  ///   - artifact: The verified staged artifact.
  ///   - expected: The saved immutable fingerprint reference to compare against.
  ///   - claim: The worker claim whose currency is rechecked before comparison.
  ///   - worker: The comparison engine.
  /// - Returns: `.matched`, `.mismatched(detail:)` or `.inconclusive(reason:)`.
  /// - Throws: `ArtifactCatalogError.referenceTransferMismatch`, `.jobSuperseded(_:)`,
  ///   `.invalidReference`, `CancellationError`, storage or worker errors.
  private func compare(
    _ artifact: StagedArtifact, expected: FingerprintReference, claim: FingerprintClaim,
    using worker: any FingerprintWorker
  ) async throws -> FingerprintJobStatus {
    let reference: StagedArtifact
    do {
      reference = try await stage(expected.blob, storageChecksum: nil)
    } catch ArtifactCatalogError.transferMismatch {
      throw ArtifactCatalogError.referenceTransferMismatch
    }
    defer { discardTemporary(reference) }
    try await repository.requireCurrent(claim)
    try Task.checkCancellation()
    let comparison = try await worker.compare(
      artifact: artifact.fileURL, against: reference.fileURL, expected: expected
    )
    switch comparison {
    case .matched: return .matched
    case .mismatched(let detail): return .mismatched(detail: detail)
    case .inconclusive(let reason): return .inconclusive(reason: reason)
    }
  }

  package init(
    repository: any ArtifactRepository, storage: any ArtifactStorage,
    dispatcher: any FingerprintDispatcher
  ) {
    self.repository = repository
    self.storage = storage
    self.dispatcher = dispatcher
  }
}
