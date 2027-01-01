import Foundation
import GRDB
import ViinoviCore

/// Verification-job persistence: request submission, claims, recovery and terminal verdicts.
///
/// Jobs live in `verification_requests`, keyed by artifact and ordered by `sequence`. A partial
/// unique index enforces at most one unfinished request per artifact, and partial indexes drive
/// the queued order and active-slot lookup. A claim token distinguishes one live execution from
/// stale or recovered attempts, so a verdict commits only while it still owns the job.
extension SQLiteArtifactRepository {
  /// Records a fingerprint job request or reuses the artifact's equivalent active request.
  ///
  /// A generate request requires no attached reference; a verify request requires one. When the
  /// artifact already has an unfinished request, the request is reused only if it has the same
  /// operation, even if the generate profile or verify reference changed. Otherwise a new row is
  /// inserted: generation stores the encoded profile with no `reference_id`, while verification
  /// points `reference_id` at the artifact's reference. Callers must submit the returned new
  /// job; an existing job is already committed and must not be submitted again.
  ///
  /// - Parameters:
  ///   - request: The generation profile or verification operation to record.
  ///   - record: The loaded registration supplied by the catalog with checksum evidence.
  ///   - now: The creation timestamp recorded on a new job.
  ///   - database: The connection inside an active write transaction.
  /// - Returns: `.existing` with the active job ID, or `.created` with the new envelope.
  /// - Throws: `ArtifactCatalogError.referenceAlreadyAttached(_:)` for generation when a
  ///   reference already exists, `.missingReference(_:)` for verification when none exists,
  ///   `.generationInProgress(_:)` when an unfinished request has another operation, plus
  ///   database, encoding or decoding errors.
  func requestFingerprint(
    _ request: FingerprintRequest, for record: ArtifactRecord, at now: Date, in database: Database
  ) throws -> FingerprintSubmission {
    let operation: FingerprintOperation
    switch request {
    case .generate(let profile):
      guard record.fingerprint == nil else {
        throw ArtifactCatalogError.referenceAlreadyAttached(record.id)
      }
      operation = .generate(profile)
    case .verify:
      guard let reference = record.fingerprint else {
        throw ArtifactCatalogError.missingReference(record.id)
      }
      operation = .verify(reference)
    }
    if let existing = try Data.fetchOne(
      database,
      sql: "SELECT id FROM verification_requests WHERE artifact_id = ? AND finished_at IS NULL",
      arguments: [encode(record.id)]
    ) {
      let id: FingerprintJobID = try decode(existing)
      guard try jobRequest(id, in: database).job.operation == operation else {
        throw ArtifactCatalogError.generationInProgress(record.id)
      }
      return .existing(id)
    }
    let job = FingerprintJob(
      id: FingerprintJobID(), artifact: record.handle, operation: operation,
      storageChecksum: record.registration.storageChecksum, createdAt: now
    )
    let artifactID = try encode(record.id)
    let profile: Data?
    if case .generate(let value) = operation { profile = try encode(value) } else { profile = nil }
    try database.execute(
      sql: """
        INSERT INTO verification_requests(
          id, artifact_id, reference_id, generation_profile, created_at
        )
        VALUES (?, ?, ?, ?, ?)
        """,
      arguments: [
        encode(job.id), artifactID, profile == nil ? artifactID : nil, profile, encode(now),
      ]
    )
    return .created(job)
  }

  /// A reconstructed verification request row paired with its active claim token.
  private struct Request {
    /// The stored job envelope with its current lifecycle status.
    let job: FingerprintJob
    /// The stored execution token, or `nil` when the request is unclaimed or finished.
    let token: UUID?
  }

  /// Rebuilds a request envelope and claim token from a row returned by `requestQuery`.
  ///
  /// The operation is decoded from `generation_profile`, falling back to the artifact's current
  /// reference for verification rows. A stored `outcome` is decoded onto the job and must be
  /// terminal; without an outcome, a non-`nil` claim marks the job `.running`. Active jobs on
  /// invalidated artifacts are rejected as inconsistent catalog state.
  ///
  /// - Parameter row: A joined row containing the request and artifact columns.
  /// - Returns: The reconstructed job and optional claim token.
  /// - Throws: `ArtifactCatalogError.invalidCatalogState` for missing references or
  ///   contradictory outcome, claim and integrity states, plus decoding errors.
  private func readRequest(_ row: Row) throws -> Request {
    let record = try artifact(decode(row["artifact_id"]), from: row)
    let operation: FingerprintOperation
    if let profile: Data = row["generation_profile"] {
      operation = .generate(try decode(profile))
    } else if let reference = record.fingerprint {
      operation = .verify(reference)
    } else {
      throw ArtifactCatalogError.invalidCatalogState
    }
    let token: UUID? = try (row["claim"] as Data?).map { try decode($0) }
    var job = FingerprintJob(
      id: try decode(row["id"]), artifact: record.handle, operation: operation,
      storageChecksum: record.registration.storageChecksum, createdAt: try decode(row["created_at"])
    )
    if let outcome: Data = row["outcome"] {
      job.status = try decode(outcome)
      job.finishedAt = try decode(row["finished_at"])
      guard !job.status.isActive else { throw ArtifactCatalogError.invalidCatalogState }
    } else if token != nil {
      job.status = .running
    }
    if job.status.isActive && record.integrity.isInvalidated {
      throw ArtifactCatalogError.invalidCatalogState
    }
    return Request(job: job, token: token)
  }

  /// Selects request rows with their artifact registration, integrity and optional reference.
  ///
  /// Callers append `WHERE` and `ORDER BY` clauses. Only `artifact_id` and the joined columns
  /// are supplied by callers; `sequence` orders rows but is not decoded.
  private var requestQuery: String {
    """
    SELECT r.id, r.artifact_id, r.created_at, r.claim, r.outcome, r.finished_at,
           r.generation_profile,
           a.registration, a.registered_at, a.integrity, f.reference
    FROM verification_requests AS r
    JOIN artifacts AS a ON a.id = r.artifact_id
    LEFT JOIN fingerprint_references AS f ON f.artifact_id = r.artifact_id
    """
  }

  /// Loads and reconstructs one verification request by job identifier.
  ///
  /// - Parameters:
  ///   - id: The identifier of the job to load.
  ///   - database: The database connection to read from.
  /// - Returns: The reconstructed job and claim token.
  /// - Throws: `ArtifactCatalogError.unknownJob(_:)` when no row matches, plus database,
  ///   decoding or `ArtifactCatalogError.invalidCatalogState` errors from `readRequest`.
  private func jobRequest(_ id: FingerprintJobID, in database: Database) throws -> Request {
    guard
      let row = try Row.fetchOne(
        database, sql: requestQuery + " WHERE r.id = ?", arguments: [encode(id)]
      )
    else { throw ArtifactCatalogError.unknownJob(id) }
    return try readRequest(row)
  }

  /// Loads a fingerprint job with its current operation, status and finish time.
  ///
  /// - Parameter id: The identifier of the job to load.
  /// - Returns: The stored job envelope; an unfinished claimed job reports `.running`.
  /// - Throws: `ArtifactCatalogError.unknownJob(_:)`, `.invalidCatalogState`, database or
  ///   decoding errors.
  package func job(_ id: FingerprintJobID) async throws -> FingerprintJob {
    try await queue.read { try jobRequest(id, in: $0).job }
  }

  /// Records durable cancellation of a job without signalling its dispatcher.
  ///
  /// Cancelling an already cancelled job is a no-op. Any other active job receives the
  /// `.cancelled` terminal outcome, clears its claim and records the current time as its finish
  /// time; another terminal outcome is never overwritten.
  ///
  /// - Parameter id: The identifier of the job to cancel.
  /// - Throws: `ArtifactCatalogError.unknownJob(_:)`, `.jobAlreadyFinished(_:)` when the job
  ///   has a different terminal outcome, `.invalidCatalogState`, or database errors.
  package func cancel(_ id: FingerprintJobID) async throws {
    try await queue.write { database in
      let job = try jobRequest(id, in: database).job
      if job.status == .cancelled { return }
      guard job.status.isActive else { throw ArtifactCatalogError.jobAlreadyFinished(id) }
      try recordOutcome(.cancelled, for: id, at: Date(), in: database)
    }
  }

  /// Lists every fingerprint request for a registration in submission order.
  ///
  /// Terminal, active, cancelled and superseded jobs are included.
  ///
  /// - Parameter id: The logical identifier of the registration.
  /// - Returns: The registration's jobs ordered by request sequence.
  /// - Throws: `ArtifactCatalogError.unknownArtifact(_:)`, `.invalidCatalogState`, database
  ///   or decoding errors.
  package func jobs(for id: ArtifactID) async throws -> [FingerprintJob] {
    try await queue.read { database in
      _ = try artifact(id, in: database)
      return try Row.fetchAll(
        database, sql: requestQuery + " WHERE r.artifact_id = ? ORDER BY r.sequence",
        arguments: [encode(id)]
      ).map { try readRequest($0).job }
    }
  }

  /// Returns the first unfinished, unclaimed job in submission order.
  ///
  /// The returned job has `.queued` status and is ready to be claimed or recovered.
  ///
  /// - Returns: The next queued job, or `nil` when the queue is empty.
  /// - Throws: `ArtifactCatalogError.invalidCatalogState` when stored rows violate invariants,
  ///   plus database or decoding errors.
  func nextRequest() async throws -> FingerprintJob? {
    try await queue.read { database in
      let row = try Row.fetchOne(
        database,
        sql: requestQuery
          + " WHERE r.finished_at IS NULL AND r.claim IS NULL ORDER BY r.sequence LIMIT 1"
      )
      return try row.map { try readRequest($0).job }
    }
  }

  /// Clears claims on every unfinished request so they can be claimed again.
  ///
  /// This is explicit crash recovery for the single exclusive local dispatcher at startup. It
  /// writes no terminal outcome or finish time, and no stored job envelope changes. Opening
  /// another connection must not call it while a live worker may still own a claim. Only the
  /// exclusive local dispatcher may recover abandoned claims at startup.
  ///
  /// - Throws: Database errors.
  func recoverInterruptedRequests() async throws {
    try await queue.write { database in
      try database.execute(
        sql: """
          UPDATE verification_requests SET claim = NULL
          WHERE finished_at IS NULL AND claim IS NOT NULL
          """
      )
    }
  }

  /// Returns all unfinished, unclaimed jobs in submission order.
  ///
  /// Each returned job has `.queued` status and is ready to be delivered.
  ///
  /// - Returns: The queued jobs ordered by request sequence.
  /// - Throws: `ArtifactCatalogError.invalidCatalogState` when stored rows violate invariants,
  ///   plus database or decoding errors.
  package func queuedRequests() async throws -> [FingerprintJob] {
    try await queue.read { database in
      try Row.fetchAll(
        database,
        sql: requestQuery + " WHERE r.finished_at IS NULL AND r.claim IS NULL ORDER BY r.sequence"
      ).map { try readRequest($0).job }
    }
  }

  /// Atomically claims a queued job for one worker execution.
  ///
  /// The stored job must still be queued and must exactly equal the supplied envelope, including
  /// its operation, artifact handle, storage checksum and creation time. A fresh claim token is
  /// stored and returned; replacing or clearing that token revokes the execution.
  ///
  /// - Parameter job: The exact job envelope to claim.
  /// - Returns: A claim carrying the envelope and its new execution token.
  /// - Throws: `ArtifactCatalogError.unknownJob(_:)`, `.jobNotQueued(_:)` when the job is
  ///   already claimed or finished, `.jobSuperseded(_:)` when the stored envelope differs,
  ///   `.invalidCatalogState`, plus database or encoding errors.
  package func claim(_ job: FingerprintJob) async throws -> FingerprintClaim {
    try await queue.write { database in
      let stored = try jobRequest(job.id, in: database).job
      guard stored.status == .queued else { throw ArtifactCatalogError.jobNotQueued(job.id) }
      guard stored == job else { throw ArtifactCatalogError.jobSuperseded(job.id) }
      let claim = FingerprintClaim(job: job, token: UUID())
      try database.execute(
        sql: "UPDATE verification_requests SET claim = ? WHERE id = ?",
        arguments: [encode(claim.token), encode(job.id)]
      )
      return claim
    }
  }

  /// Loads the active execution claim for a job in a read transaction.
  ///
  /// - Parameter id: The identifier of the job to inspect.
  /// - Returns: The active claim, or `nil` when the job has no stored claim token.
  /// - Throws: `ArtifactCatalogError.unknownJob(_:)`, `.invalidCatalogState`, database or
  ///   decoding errors.
  package func runningClaim(for id: FingerprintJobID) async throws -> FingerprintClaim? {
    try await queue.read { try runningClaim(for: id, in: $0) }
  }

  /// Reconstructs a running claim from a stored request row inside an existing connection.
  ///
  /// The stored request must carry a claim token. Because `readRequest` reports claimed active
  /// rows as `.running`, the returned job is reset to `.queued` to match the envelope that was
  /// claimed and is compared by `requireCurrent`.
  ///
  /// - Parameters:
  ///   - id: The identifier of the job to inspect.
  ///   - database: The database connection to read from.
  /// - Returns: The active claim, or `nil` when no claim token is stored.
  /// - Throws: `ArtifactCatalogError.unknownJob(_:)`, `.invalidCatalogState`, database or
  ///   decoding errors.
  private func runningClaim(
    for id: FingerprintJobID, in database: Database
  ) throws -> FingerprintClaim? {
    let stored = try jobRequest(id, in: database)
    guard let token = stored.token else { return nil }
    var job = stored.job
    job.status = .queued
    return FingerprintClaim(job: job, token: token)
  }

  /// Verifies in a read transaction that a claim still owns its job.
  ///
  /// - Parameter claim: The claim to validate against the stored token and envelope.
  /// - Throws: `ArtifactCatalogError.jobSuperseded(_:)` when the token or job no longer match,
  ///   `ArtifactCatalogError.unknownJob(_:)` when the job is missing, plus
  ///   `.invalidCatalogState`, database or decoding errors.
  package func requireCurrent(_ claim: FingerprintClaim) async throws {
    try await queue.read { try requireCurrent(claim, in: $0) }
  }

  /// Verifies inside an existing connection that a claim still owns its job.
  ///
  /// Used by write transactions before releasing or committing a claim.
  ///
  /// - Parameters:
  ///   - claim: The claim to validate against the stored token and envelope.
  ///   - database: The database connection to read from.
  /// - Throws: `ArtifactCatalogError.jobSuperseded(_:)`, `.unknownJob(_:)`,
  ///   `.invalidCatalogState`, database or decoding errors.
  private func requireCurrent(_ claim: FingerprintClaim, in database: Database) throws {
    guard let current = try runningClaim(for: claim.job.id, in: database),
      current.token == claim.token,
      current.job == claim.job
    else {
      throw ArtifactCatalogError.jobSuperseded(claim.job.id)
    }
  }

  /// Returns a current claim to the queued state without finishing the job.
  ///
  /// The claim token is cleared inside a write transaction after validation, leaving the job
  /// unfinished and claimable again. Only an owner performing explicit recovery may call this;
  /// opening another connection must not steal a live claim.
  ///
  /// - Parameter claim: The current claim to release back to the queue.
  /// - Throws: `ArtifactCatalogError.jobSuperseded(_:)` when the claim is stale,
  ///   `.unknownJob(_:)` when the job is missing, `.invalidCatalogState`, plus database errors.
  package func requeueInterrupted(_ claim: FingerprintClaim) async throws {
    try await queue.write { database in
      try requireCurrent(claim, in: database)
      try database.execute(
        sql: "UPDATE verification_requests SET claim = NULL WHERE id = ?",
        arguments: [encode(claim.job.id)]
      )
    }
  }

  /// Atomically commits a terminal status for the current claim.
  ///
  /// The write runs in an unstructured task so caller cancellation cannot abort GRDB while the
  /// terminal outcome is being persisted, including during commit.
  ///
  /// - Parameters:
  ///   - claim: The current worker claim.
  ///   - status: The terminal status to commit; it must not be active or `.superseded`.
  /// - Returns: The job with its committed terminal status and finish time.
  /// - Throws: `ArtifactCatalogError.jobSuperseded(_:)`, `.invalidCatalogState`,
  ///   `.invalidReference`, `.invalidated(_:)`, `.referenceAlreadyAttached(_:)`, plus
  ///   database or encoding errors.
  package func finish(
    _ claim: FingerprintClaim, status: FingerprintJobStatus
  ) async throws -> FingerprintJob {
    // GRDB cancels async writes with the caller. Once claimed, the terminal
    // outcome must survive cancellation, including cancellation during commit.
    try await Task { try await commitVerdict(claim, status: status) }.value
  }

  /// Validates and persists a terminal verdict inside one write transaction.
  ///
  /// Rejects inactive or `.superseded` statuses. A `.generated` verdict must come from a
  /// generate job with the same profile, and its reference is attached to the usable
  /// registration before the outcome is recorded. Generate jobs may not finish as matched or
  /// mismatched. After recording the outcome, `.matched` marks integrity verified with the job
  /// reference, `.mismatched` quarantines the registration with fingerprint-mismatch evidence,
  /// and other statuses leave integrity unchanged.
  ///
  /// - Parameters:
  ///   - claim: The claim that must still be current.
  ///   - status: The terminal status to commit.
  /// - Returns: The job with the committed status and finish time.
  /// - Throws: `ArtifactCatalogError.jobSuperseded(_:)`, `.invalidCatalogState`,
  ///   `.invalidReference`, `.invalidated(_:)`, `.unknownArtifact(_:)`,
  ///   `.referenceAlreadyAttached(_:)`, plus database or encoding errors.
  private func commitVerdict(
    _ claim: FingerprintClaim, status: FingerprintJobStatus
  ) async throws -> FingerprintJob {
    try await queue.write { database in
      try requireCurrent(claim, in: database)
      guard !status.isActive, status != .superseded else {
        throw ArtifactCatalogError.invalidCatalogState
      }
      if case .generated(let reference) = status {
        guard case .generate(let profile) = claim.job.operation, reference.profile == profile else {
          throw ArtifactCatalogError.invalidReference
        }
        let record = try usable(claim.job.artifact.id, in: database)
        try attach(reference, to: record, in: database)
      } else if case .generate = claim.job.operation, status == .matched || status.isMismatch {
        throw ArtifactCatalogError.invalidCatalogState
      }
      let now = Date()
      var job = claim.job
      job.status = status
      job.finishedAt = now
      try recordOutcome(status, for: job.id, at: now, in: database)
      switch status {
      case .matched:
        try setIntegrity(.verified(job: job.id, timestamp: now), for: job.artifact.id, in: database)
      case .mismatched(let detail):
        try quarantine(
          job.artifact.id, reason: .fingerprintMismatch(job: job.id, detail: detail), at: now,
          in: database
        )
      default:
        break
      }
      return job
    }
  }

  /// Stores a terminal outcome, clears the claim and finishes the request row.
  ///
  /// A terminal outcome removes the job from the partial queue index and releases the
  /// artifact's active slot without losing its history.
  ///
  /// - Parameters:
  ///   - status: The terminal outcome to persist.
  ///   - id: The identifier of the request row to finish.
  ///   - time: The finish timestamp to store.
  ///   - database: The connection inside an active write transaction.
  /// - Throws: Database or encoding errors.
  private func recordOutcome(
    _ status: FingerprintJobStatus, for id: FingerprintJobID, at time: Date, in database: Database
  ) throws {
    try database.execute(
      sql: """
        UPDATE verification_requests SET claim = NULL, outcome = ?, finished_at = ?
        WHERE id = ?
        """, arguments: [encode(status), encode(time), encode(id)]
    )
  }
}
