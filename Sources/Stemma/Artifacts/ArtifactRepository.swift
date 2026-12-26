import Foundation

/// A claim identifies one execution, even if the same request is retried after a crash.
struct FingerprintClaim: Sendable {
  let job: FingerprintJob
  let token: UUID
}

/// Each mutation checks its preconditions and persists all related evidence atomically.
/// Only inspection loads an artifact's observation history.
protocol ArtifactRepository: Sendable {
  func register(_ registration: ArtifactRegistration) async throws -> ArtifactID
  func artifact(_ id: ArtifactID) async throws -> ArtifactRecord
  func inspect(_ id: ArtifactID) async throws -> ArtifactRecord
  func lookup(digest: ArtifactDigest) async throws -> [ArtifactID]
  func attachFingerprint(_ reference: FingerprintReference, to id: ArtifactID) async throws
  func recordTransferRejection(_ id: ArtifactID) async throws
  func invalidate(_ id: ArtifactID, reason: ArtifactInvalidation) async throws

  /// A mismatch quarantines the artifact. A successful request returns a job only
  /// for the caller that created it. Concurrent callers receive the same ID.
  func recordChecksum(
    _ result: ChecksumVerification, for id: ArtifactID, request: FingerprintRequest?
  ) async throws -> FingerprintSubmission?

  func job(_ id: FingerprintJobID) async throws -> FingerprintJob
  func cancel(_ id: FingerprintJobID) async throws
  func jobs(for id: ArtifactID) async throws -> [FingerprintJob]
  func queuedRequests() async throws -> [FingerprintJob]
  func claim(_ job: FingerprintJob) async throws -> FingerprintClaim
  func runningClaim(for id: FingerprintJobID) async throws -> FingerprintClaim?
  func requireCurrent(_ claim: FingerprintClaim) async throws
  func finish(_ claim: FingerprintClaim, status: FingerprintJobStatus) async throws
    -> FingerprintJob
  func requeueInterrupted(_ claim: FingerprintClaim) async throws
}

enum FingerprintRequest: Sendable {
  case generate(FingerprintProfile)
  case verify
}

enum FingerprintSubmission: Sendable {
  case existing(FingerprintJobID)
  case created(FingerprintJob)
}
