import Foundation

/// A claim identifies one execution, even if the same request is retried after a crash.
///
/// A fresh token is generated for each claim; clearing or replacing it revokes the execution.
package struct FingerprintClaim: Sendable {
  /// The exact job envelope that was claimed.
  package let job: FingerprintJob
  /// The unique execution token identifying this claim.
  package let token: UUID

  package init(job: FingerprintJob, token: UUID) {
    self.job = job
    self.token = token
  }
}

/// Each mutation checks its preconditions and persists all related evidence atomically.
/// Only inspection loads an artifact's observation history.
///
/// Implementations must reject stale claims and unbound fingerprint references, preserve the
/// first invalidation reason and supersede unfinished jobs when an artifact is quarantined.
/// Storage, engine and dispatch work happens outside repository transactions.
package protocol ArtifactRepository: Sendable {

  /// Creates a registration with a new logical ID and records its expected state.
  ///
  /// The registration starts `.unverified`. A provided initial fingerprint reference is stored
  /// without marking the artifact verified. A location retired from reuse is rejected.
  ///
  /// - Parameter registration: The registration to validate and persist.
  /// - Returns: The newly allocated logical artifact ID.
  /// - Throws: `ArtifactCatalogError.invalidRegistration` when validation fails or the pinned
  ///   location is retired, plus persistence errors.
  func register(_ registration: ArtifactRegistration) async throws -> ArtifactID

  /// Loads the current registration, reference and integrity without observation history.
  ///
  /// Invalidated records are returned so callers can inspect their state; callers that require
  /// a usable artifact must reject `.invalidated`.
  ///
  /// - Parameter id: The logical identifier of the registration to load.
  /// - Returns: The stored record with an empty observation list.
  /// - Throws: `ArtifactCatalogError.unknownArtifact(_:)` or `.invalidCatalogState`.
  func artifact(_ id: ArtifactID) async throws -> ArtifactRecord

  /// Loads a registration together with its observation history in commit order.
  ///
  /// This is the only read that populates `ArtifactRecord.observations`. Invalidated records
  /// remain inspectable.
  ///
  /// - Parameter id: The logical identifier of the registration to inspect.
  /// - Returns: The stored record with its ordered observations.
  /// - Throws: `ArtifactCatalogError.unknownArtifact(_:)` or `.invalidCatalogState`.
  func inspect(_ id: ArtifactID) async throws -> ArtifactRecord

  /// Finds every registration whose exact blob digest matches the given digest.
  ///
  /// Matching requires both the canonical algorithm and raw digest bytes to be equal. Results
  /// include quarantined registrations and preserve insertion order.
  ///
  /// - Parameter digest: The exact digest to look up.
  /// - Returns: All matching logical IDs in registration order, or an empty array when the
  ///   digest is invalid or no registration matches.
  func lookup(digest: ArtifactDigest) async throws -> [ArtifactID]

  /// Binds the first fingerprint reference to a usable registration.
  ///
  /// The reference must be valid and target the registration's exact blob digest. An existing
  /// reference, an unfinished fingerprint request or an invalidated registration blocks
  /// attachment. Integrity remains unchanged and a `.referenceAttached` observation is
  /// appended.
  ///
  /// - Parameters:
  ///   - reference: The immutable reference to bind.
  ///   - id: The logical identifier of the registration.
  /// - Throws: `ArtifactCatalogError.invalidated(_:)`, `.generationInProgress(_:)`,
  ///   `.referenceAlreadyAttached(_:)`, `.invalidReference`, `.unknownArtifact(_:)` or
  ///   `.invalidCatalogState`.
  func attachFingerprint(_ reference: FingerprintReference, to id: ArtifactID) async throws

  /// Appends transfer-rejection evidence without changing the registration's integrity.
  ///
  /// A failed transfer is an operational event, not proof that the stored object is corrupt.
  ///
  /// - Parameter id: The logical identifier of the registration whose transfer failed.
  /// - Throws: Persistence errors.
  func recordTransferRejection(_ id: ArtifactID) async throws

  /// Quarantines a registration using the supplied evidence, preserving the first reason.
  ///
  /// For checksum or manual reasons, the pinned location is retired from the reuse index and
  /// every registration sharing it is invalidated. A fingerprint mismatch invalidates only the
  /// named registration. The mutation records integrity and observation evidence and supersedes
  /// any unfinished request. Repeating the call after invalidation is a no-op.
  ///
  /// - Parameters:
  ///   - id: The logical identifier of the registration to quarantine.
  ///   - reason: The evidence justifying quarantine.
  /// - Throws: `ArtifactCatalogError.unknownArtifact(_:)`, `.invalidCatalogState` or
  ///   persistence errors.
  func invalidate(_ id: ArtifactID, reason: ArtifactInvalidation) async throws

  /// A mismatch quarantines the artifact. A successful request returns a job only
  /// for the caller that created it. Concurrent callers receive the same ID.
  ///
  /// Every call first requires a usable registration and appends a `.checksum` observation.
  /// A `.mismatched` result quarantines the registration and returns `nil` regardless of the
  /// requested operation. A `.matched` or `.unavailable` result with no request returns `nil`.
  /// With a request, it atomically enforces the operation's preconditions and creates a job or
  /// reuses the active equivalent job.
  ///
  /// - Parameters:
  ///   - result: The checksum verification evidence to record.
  ///   - id: The logical identifier of the registration.
  ///   - request: An optional generate or verify request to commit with the evidence.
  /// - Returns: `nil` when no request was made or a mismatch was recorded; otherwise the
  ///   existing active job or the newly created job.
  /// - Throws: `ArtifactCatalogError.invalidated(_:)`, `.referenceAlreadyAttached(_:)`,
  ///   `.missingReference(_:)`, `.generationInProgress(_:)`, `.unknownArtifact(_:)` or
  ///   `.invalidCatalogState`.
  func recordChecksum(
    _ result: ChecksumVerification, for id: ArtifactID, request: FingerprintRequest?
  ) async throws -> FingerprintSubmission?

  /// Loads a fingerprint job with its current operation, status and finish time.
  ///
  /// An unfinished request with a claim is reported as `.running`; an unclaimed unfinished
  /// request is `.queued`. The stored job's envelope is reconstructed from the registration
  /// and immutable reference.
  ///
  /// - Parameter id: The identifier of the job to load.
  /// - Returns: The stored job envelope and status.
  /// - Throws: `ArtifactCatalogError.unknownJob(_:)` or `.invalidCatalogState`.
  func job(_ id: FingerprintJobID) async throws -> FingerprintJob

  /// Records durable cancellation of a job without signalling the dispatcher.
  ///
  /// A queued or running job receives the `.cancelled` terminal outcome, clears any claim and
  /// sets its finish time. Cancelling an already cancelled job is a no-op. Another terminal
  /// outcome cannot be overwritten.
  ///
  /// - Parameter id: The identifier of the job to cancel.
  /// - Throws: `ArtifactCatalogError.unknownJob(_:)`, `.jobAlreadyFinished(_:)` when the job
  ///   already has a different terminal outcome, or `.invalidCatalogState`.
  func cancel(_ id: FingerprintJobID) async throws

  /// Lists every fingerprint request for a registration in submission order.
  ///
  /// Terminal, active, cancelled and superseded jobs are included.
  ///
  /// - Parameter id: The logical identifier of the registration.
  /// - Returns: The registration's jobs ordered by request sequence.
  /// - Throws: `ArtifactCatalogError.unknownArtifact(_:)` or `.invalidCatalogState`.
  func jobs(for id: ArtifactID) async throws -> [FingerprintJob]

  /// Returns all unfinished, unclaimed jobs in submission order.
  ///
  /// Each returned job has queued status and is ready to be claimed or redelivered.
  ///
  /// - Returns: The queued jobs ordered by request sequence.
  /// - Throws: `ArtifactCatalogError.invalidCatalogState` when stored rows violate invariants.
  func queuedRequests() async throws -> [FingerprintJob]

  /// Atomically claims a queued job for one worker execution.
  ///
  /// The stored job must be queued and must exactly equal the supplied envelope, including its
  /// operation, artifact handle, expected checksum and creation time. A fresh claim token is
  /// stored and returned.
  ///
  /// - Parameter job: The exact job envelope to claim.
  /// - Returns: The claim carrying the envelope and its new execution token.
  /// - Throws: `ArtifactCatalogError.unknownJob(_:)`, `.jobNotQueued(_:)` when the job is
  ///   already claimed or finished, `.jobSuperseded(_:)` when the envelope differs or
  ///   `.invalidCatalogState`.
  func claim(_ job: FingerprintJob) async throws -> FingerprintClaim

  /// Loads the active execution claim for a job, if it is currently claimed.
  ///
  /// The returned claim's job has queued status, matching the envelope presented at claim time.
  ///
  /// - Parameter id: The identifier of the job to inspect.
  /// - Returns: The active claim, or `nil` when the job has no stored claim token.
  /// - Throws: `ArtifactCatalogError.unknownJob(_:)` or `.invalidCatalogState`.
  func runningClaim(for id: FingerprintJobID) async throws -> FingerprintClaim?

  /// Verifies that the claim still owns the job with the same token and envelope.
  ///
  /// Call this after asynchronous work and before committing a verdict or attaching a
  /// reference. Revocation by cancellation, invalidation or recovery makes the claim stale.
  ///
  /// - Parameter claim: The claim to validate.
  /// - Throws: `ArtifactCatalogError.jobSuperseded(_:)` when the token or envelope no longer
  ///   matches the stored job, or `.unknownJob(_:)` when the job is missing.
  func requireCurrent(_ claim: FingerprintClaim) async throws

  /// Atomically commits a terminal job status for the current claim.
  ///
  /// The claim must still be current. The status must be terminal and must not be
  /// `.superseded`; a generated reference must match the claimed generate profile, and a
  /// generate job cannot finish as matched or mismatched. Finishing `.generated` attaches the
  /// validated reference, `.matched` records verified integrity and `.mismatched` quarantines
  /// the registration with fingerprint-mismatch evidence. The claim is cleared and the finish
  /// time is recorded. The write survives caller cancellation once the claim exists.
  ///
  /// - Parameters:
  ///   - claim: The current worker claim.
  ///   - status: The terminal status to commit.
  /// - Returns: The job with its committed terminal status and finish time.
  /// - Throws: `ArtifactCatalogError.jobSuperseded(_:)`, `.invalidCatalogState`,
  ///   `.invalidReference`, `.invalidated(_:)` or persistence errors.
  func finish(_ claim: FingerprintClaim, status: FingerprintJobStatus) async throws
    -> FingerprintJob

  /// Returns a current interrupted claim to the queued state for recovery.
  ///
  /// The claim token is cleared after validating that the claim is still current. No terminal
  /// outcome or finish time is written, so the same request can be claimed again. Only an
  /// owner performing explicit recovery may call this; merely opening another connection must
  /// not steal a live claim.
  ///
  /// - Parameter claim: The current claim to release back to the queue.
  /// - Throws: `ArtifactCatalogError.jobSuperseded(_:)` when the claim is stale or
  ///   `.unknownJob(_:)` when the job is missing.
  func requeueInterrupted(_ claim: FingerprintClaim) async throws
}

/// A fingerprint operation to commit with checksum evidence.
package enum FingerprintRequest: Sendable {
  /// Requests generation of the first immutable reference using the given profile.
  case generate(FingerprintProfile)
  /// Requests recomputation and comparison against the attached reference.
  case verify
}

/// The outcome of recording a fingerprint request.
package enum FingerprintSubmission: Sendable {
  /// An equivalent active request already existed; its job ID is returned without a new job.
  case existing(FingerprintJobID)
  /// A new job was committed and must be submitted to the dispatcher.
  case created(FingerprintJob)
}
