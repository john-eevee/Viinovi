import Foundation

/// Logical identity of an asynchronous fingerprint job, independent of its artifact and operation.
///
/// The ID is allocated locally when a request is committed and is also used by the dispatcher
/// to deduplicate submissions and to identify temporary fingerprint references published for a
/// job.
package struct FingerprintJobID: Codable, Hashable, Sendable {
  /// The underlying UUID persisted and transported for this job.
  package let rawValue: UUID

  /// Creates a fingerprint job identifier.
  ///
  /// - Parameter rawValue: The UUID to wrap. Omit it to generate a new random identifier.
  package init(_ rawValue: UUID = UUID()) {
    self.rawValue = rawValue
  }
}

/// A worker's comparison of an artifact with its preserved fingerprint file.
/// Operational errors are thrown; incompatible representations are inconclusive.
package enum FingerprintComparison: Codable, Equatable, Sendable {
  /// The artifact's fingerprint matches the preserved reference.
  case matched
  /// The artifact's fingerprint differs from the preserved reference.
  ///
  /// The associated detail describes the differing roots for diagnostics. A mismatch is
  /// compatible evidence and quarantines the registration.
  case mismatched(detail: String)
  /// The comparison could not establish match or mismatch because the reference or profile is
  /// incompatible with this worker.
  ///
  /// The associated reason explains why the comparison was inconclusive. It is not evidence that
  /// the artifact differs from its reference.
  case inconclusive(reason: String)
}

/// Compares a staged artifact with a preserved fingerprint file.
/// Both inputs have been checked against their exact byte identities.
///
/// Operational failures such as I/O errors, unsupported profiles or malformed references are
/// thrown. The worker returns an inconclusive result only when the representations are valid but
/// cannot be compared.
package protocol FingerprintWorker: Sendable {
  /// Compares the staged artifact against the staged reference file.
  ///
  /// - Parameters:
  ///   - artifact: The local file containing the artifact's verified bytes.
  ///   - against: The local file containing the preserved fingerprint reference bytes.
  ///   - expected: The reference metadata describing the file at `against`.
  /// - Returns: `.matched`, `.mismatched(detail:)` or `.inconclusive(reason:)`.
  /// - Throws: Operational errors, `ArtifactCatalogError.invalidReference` or
  ///   `CancellationError`.
  func compare(
    artifact: URL,
    against reference: URL,
    expected: FingerprintReference
  ) async throws -> FingerprintComparison
}

/// Generates and publishes an immutable fingerprint reference for an artifact.
/// Generation consumes a checked file and publishes a separate immutable reference.
package protocol FingerprintGenerator: Sendable {
  /// Generates a fingerprint file for the verified artifact and publishes it.
  ///
  /// - Parameters:
  ///   - artifact: The local file containing the artifact's verified bytes.
  ///   - digest: The exact byte digest of the artifact, bound into the reference.
  ///   - profile: The format, comparison mode and schema version to use.
  ///   - job: The job identifier used to namespace the published reference.
  /// - Returns: A reference whose digest and profile describe the generated file.
  /// - Throws: `ArtifactCatalogError.unsupportedProfile`, publishing or I/O errors, or
  ///   `CancellationError`.
  func generate(
    artifact: URL, digest: ArtifactDigest, profile: FingerprintProfile, job: FingerprintJobID
  ) async throws -> FingerprintReference
}

/// The work requested by a fingerprint job.
package enum FingerprintOperation: Codable, Equatable, Sendable {
  /// Generates and attaches the artifact's first reference using the given profile.
  case generate(FingerprintProfile)
  /// Recomputes an artifact's fingerprint and compares it with the given saved reference.
  case verify(FingerprintReference)
}

/// The lifecycle and terminal outcome of a fingerprint job.
package enum FingerprintJobStatus: Codable, Equatable, Sendable {
  /// The job was committed but has not been claimed by a worker.
  case queued
  /// A worker holds a current claim on the job.
  case running
  /// Generation finished and the associated reference was validated and attached.
  case generated(FingerprintReference)
  /// Verification found the artifact fingerprint equal to the saved reference.
  case matched
  /// Verification found a compatible mismatch; the associated detail describes the difference.
  ///
  /// A committed mismatch quarantines the registration with fingerprint-mismatch evidence.
  case mismatched(detail: String)
  /// Verification could not compare compatible representations; the associated reason explains
  /// why. This outcome does not invalidate the registration.
  case inconclusive(reason: String)
  /// Execution failed operationally with the associated reason.
  case failed(reason: String)
  /// The job was explicitly cancelled before committing another terminal outcome.
  case cancelled
  /// The job lost ownership of its claim because the request was cancelled, superseded or
  /// recovered; its result must be discarded.
  case superseded

  /// Whether this status is a compatible fingerprint mismatch.
  package var isMismatch: Bool {
    if case .mismatched = self { return true }
    return false
  }

  /// Whether the job has not yet reached a terminal outcome.
  package var isActive: Bool {
    switch self {
    case .queued, .running: true
    default: false
    }
  }
}

/// Durable job envelope. A job snapshots the input and its profile or saved reference.
///
/// The envelope is persisted before dispatch so execution can be recovered after a crash or
/// failed submission. A stored job must match its envelope exactly when claimed.
package struct FingerprintJob: Codable, Equatable, Sendable {
  /// The unique job identifier used for deduplication, claims and temporary references.
  package let id: FingerprintJobID
  /// The logical registration and pinned byte identity to fetch and check.
  package let artifact: ArtifactHandle
  /// Whether the job generates a new reference or verifies against a saved one.
  package let operation: FingerprintOperation
  /// The optional whole-object checksum captured at import, carried for integrity checks.
  let storageChecksum: ArtifactDigest?
  /// When the request was committed.
  package let createdAt: Date
  /// The current lifecycle state; defaults to `.queued` for a newly committed job.
  package var status: FingerprintJobStatus = .queued
  /// When the job committed a terminal status, or `nil` while it is active.
  package var finishedAt: Date?

  package init(
    id: FingerprintJobID, artifact: ArtifactHandle, operation: FingerprintOperation,
    storageChecksum: ArtifactDigest? = nil, createdAt: Date, status: FingerprintJobStatus = .queued,
    finishedAt: Date? = nil
  ) {
    self.id = id
    self.artifact = artifact
    self.operation = operation
    self.storageChecksum = storageChecksum
    self.createdAt = createdAt
    self.status = status
    self.finishedAt = finishedAt
  }
}

/// Handoff boundary between the durable job queue and a job executor.
/// Submit a committed fingerprint request. A transport must deduplicate by job ID
/// and tolerate replay after an ambiguous failure. Acceptance is independent of execution.
package protocol FingerprintDispatcher: Sendable {
  /// Submits a committed job for eventual execution.
  ///
  /// Implementations must deduplicate by job ID and tolerate replay after an ambiguous failure.
  /// Acceptance is independent of execution; execution is driven from the repository's queue.
  ///
  /// - Parameter job: The committed job envelope to submit.
  /// - Throws: Transport or submission errors. The job remains recoverable from the repository.
  func submit(_ job: FingerprintJob) async throws
  /// Stop a live execution after the repository has revoked its claim.
  ///
  /// - Parameter id: The identifier of the job whose live worker task should be cancelled.
  func cancel(_ id: FingerprintJobID) async
}

extension FingerprintDispatcher {
  /// Recover the handoff after a process exit or failed submission. Claims protect
  /// against a delivery racing this read. The dispatcher controls when to retry.
  ///
  /// Reads every queued job from the repository and submits it through this dispatcher.
  ///
  /// - Parameter repository: The repository whose queued requests should be replayed.
  /// - Throws: Repository read errors or the first submission error; remaining queued jobs are
  ///   left unsubmitted and can be replayed again.
  func replayQueued(from repository: any ArtifactRepository) async throws {
    for job in try await repository.queuedRequests() {
      try await submit(job)
    }
  }
}

/// Publishes an encoded fingerprint reference as an immutable blob.
///
/// The worker separates computation from storage so publishing can be backed by the artifact
/// catalog's storage connector. Implementations must store `bytes` unchanged and namespace the
/// object by the supplied job identifier.
package protocol FingerprintPublisher: Sendable {
  /// Publishes the encoded fingerprint file for a job.
  ///
  /// - Parameters:
  ///   - bytes: The encoded fingerprint reference to store.
  ///   - job: The job identifier used to namespace the published object.
  /// - Returns: The pinned location, digest and byte count of the published blob.
  /// - Throws: Storage or configuration errors from the publisher.
  func publishFingerprint(_ bytes: Data, job: FingerprintJobID) async throws -> ArtifactBlob
}

extension FingerprintJobStatus {
  /// The stable lowercase JSON label for this job status.
  package var label: String {
    switch self {
    case .queued: "queued"
    case .running: "running"
    case .generated: "generated"
    case .matched: "matched"
    case .mismatched: "mismatched"
    case .inconclusive: "inconclusive"
    case .failed: "failed"
    case .cancelled: "cancelled"
    case .superseded: "superseded"
    }
  }
}
