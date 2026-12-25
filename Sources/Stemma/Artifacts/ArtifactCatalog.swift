import Foundation

/// Coordinates immutable registrations, pinned storage and fingerprint verification.
/// The repository rechecks preconditions at each write after asynchronous work.
struct ArtifactCatalog: Sendable {
  let repository: any ArtifactRepository
  let storage: any ArtifactStorage
  let dispatcher: any FingerprintDispatcher

  func register(_ registration: ArtifactRegistration) async throws -> ArtifactID {
    guard registration.isValid else { throw ArtifactCatalogError.invalidRegistration }
    return try await repository.register(registration)
  }

  func inspect(_ id: ArtifactID) async throws -> ArtifactRecord {
    try await repository.inspect(id)
  }

  func resolve(_ id: ArtifactID) async throws -> ArtifactHandle {
    try await usableArtifact(id).handle
  }

  func attachFingerprint(_ reference: FingerprintReference, to id: ArtifactID) async throws {
    try await repository.attachFingerprint(reference, to: id)
  }

  func invalidate(_ id: ArtifactID, reason: ArtifactInvalidation) async throws {
    try await repository.invalidate(id, reason: reason)
  }

  /// Compare pinned metadata before downloading or creating a verification request.
  func checksum(_ id: ArtifactID) async throws -> ChecksumVerification {
    let record = try await usableArtifact(id)
    return try await checkMetadata(record)
  }

  private func checkMetadata(_ record: ArtifactRecord) async throws -> ChecksumVerification {
    let result = try await metadataChecksum(for: record)
    _ = try await repository.recordChecksum(result, for: record.id, requestingVerification: false)
    return result
  }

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
  func fetch(_ id: ArtifactID) async throws -> StagedArtifact {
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

  /// Persist the gate evidence and request together before handing off the immutable
  /// envelope. A failed handoff leaves a replayable request with the same identity.
  func fingerprint(_ id: ArtifactID) async throws -> FingerprintJobID {
    let record = try await usableArtifact(id)
    guard record.fingerprint != nil else { throw ArtifactCatalogError.missingReference(id) }
    let result = try await metadataChecksum(for: record)
    guard
      let request = try await repository.recordChecksum(
        result, for: id, requestingVerification: true
      )
    else {
      throw ArtifactCatalogError.checksumMismatch(id)
    }
    switch request {
    case .existing(let id):
      return id
    case .created(let job):
      try await dispatcher.submit(job)
      return job.id
    }
  }

  func verify(_ id: ArtifactID) async throws -> FingerprintJobID {
    try await fingerprint(id)
  }

  /// Worker entry point. Redelivery must claim the exact envelope before any I/O.
  func runFingerprintJob(
    _ job: FingerprintJob, using worker: any FingerprintWorker
  ) async throws -> FingerprintJob {
    let claim = try await repository.claim(job)
    let status: FingerprintJobStatus
    do {
      let comparison = try await compare(claim, using: worker)
      try Task.checkCancellation()
      switch comparison {
      case .matched: status = .matched
      case .mismatched(let detail): status = .mismatched(detail: detail)
      case .inconclusive(let reason): status = .inconclusive(reason: reason)
      }
    } catch {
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

  private func stage(
    _ blob: ArtifactBlob, storageChecksum: ArtifactDigest?
  ) async throws -> StagedArtifact {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("stemma-artifact-\(UUID().uuidString)", isDirectory: true)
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

  private func discardTemporary(_ staged: StagedArtifact) {
    // Best effort on failure paths. The staging directory never constitutes a catalog object.
    do {
      try staged.discard()
    } catch {
      // The catalog verdict is independent of temporary-file cleanup.
    }
  }

  private func usableArtifact(_ id: ArtifactID) async throws -> ArtifactRecord {
    let record = try await repository.artifact(id)
    guard !record.integrity.isInvalidated else { throw ArtifactCatalogError.invalidated(id) }
    return record
  }

  private func compare(
    _ claim: FingerprintClaim, using worker: any FingerprintWorker
  ) async throws -> FingerprintComparison {
    let job = claim.job
    let artifact = try await fetch(job.artifact.id)
    defer { discardTemporary(artifact) }
    try await repository.requireCurrent(claim)
    let reference: StagedArtifact
    do {
      reference = try await stage(job.reference.blob, storageChecksum: nil)
    } catch ArtifactCatalogError.transferMismatch {
      throw ArtifactCatalogError.referenceTransferMismatch
    }
    defer { discardTemporary(reference) }
    try await repository.requireCurrent(claim)
    try Task.checkCancellation()
    return try await worker.compare(
      artifact: artifact.fileURL, against: reference.fileURL, profile: job.reference.profile
    )
  }

}
