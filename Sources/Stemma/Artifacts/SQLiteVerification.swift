import Foundation
import GRDB

extension SQLiteArtifactRepository {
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

  private struct Request {
    let job: FingerprintJob
    let token: UUID?
  }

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

  private func jobRequest(_ id: FingerprintJobID, in database: Database) throws -> Request {
    guard
      let row = try Row.fetchOne(
        database, sql: requestQuery + " WHERE r.id = ?", arguments: [encode(id)]
      )
    else { throw ArtifactCatalogError.unknownJob(id) }
    return try readRequest(row)
  }

  func job(_ id: FingerprintJobID) async throws -> FingerprintJob {
    try await queue.read { try jobRequest(id, in: $0).job }
  }

  func cancel(_ id: FingerprintJobID) async throws {
    try await queue.write { database in
      let job = try jobRequest(id, in: database).job
      if job.status == .cancelled { return }
      guard job.status.isActive else { throw ArtifactCatalogError.jobAlreadyFinished(id) }
      try recordOutcome(.cancelled, for: id, at: Date(), in: database)
    }
  }

  func jobs(for id: ArtifactID) async throws -> [FingerprintJob] {
    try await queue.read { database in
      _ = try artifact(id, in: database)
      return try Row.fetchAll(
        database, sql: requestQuery + " WHERE r.artifact_id = ? ORDER BY r.sequence",
        arguments: [encode(id)]
      ).map { try readRequest($0).job }
    }
  }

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

  /// Only the exclusive local dispatcher may recover abandoned claims at startup.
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

  func queuedRequests() async throws -> [FingerprintJob] {
    try await queue.read { database in
      try Row.fetchAll(
        database,
        sql: requestQuery + " WHERE r.finished_at IS NULL AND r.claim IS NULL ORDER BY r.sequence"
      ).map { try readRequest($0).job }
    }
  }

  func claim(_ job: FingerprintJob) async throws -> FingerprintClaim {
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

  func runningClaim(for id: FingerprintJobID) async throws -> FingerprintClaim? {
    try await queue.read { try runningClaim(for: id, in: $0) }
  }

  private func runningClaim(
    for id: FingerprintJobID, in database: Database
  ) throws -> FingerprintClaim? {
    let stored = try jobRequest(id, in: database)
    guard let token = stored.token else { return nil }
    var job = stored.job
    job.status = .queued
    return FingerprintClaim(job: job, token: token)
  }

  func requireCurrent(_ claim: FingerprintClaim) async throws {
    try await queue.read { try requireCurrent(claim, in: $0) }
  }

  private func requireCurrent(_ claim: FingerprintClaim, in database: Database) throws {
    guard let current = try runningClaim(for: claim.job.id, in: database),
      current.token == claim.token,
      current.job == claim.job
    else {
      throw ArtifactCatalogError.jobSuperseded(claim.job.id)
    }
  }

  /// Explicit recovery only. Opening another connection must never steal a live claim.
  func requeueInterrupted(_ claim: FingerprintClaim) async throws {
    try await queue.write { database in
      try requireCurrent(claim, in: database)
      try database.execute(
        sql: "UPDATE verification_requests SET claim = NULL WHERE id = ?",
        arguments: [encode(claim.job.id)]
      )
    }
  }

  func finish(
    _ claim: FingerprintClaim, status: FingerprintJobStatus
  ) async throws -> FingerprintJob {
    // GRDB cancels async writes with the caller. Once claimed, the terminal
    // outcome must survive cancellation, including cancellation during commit.
    try await Task { try await commitVerdict(claim, status: status) }.value
  }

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

  /// A terminal outcome removes the job from the partial queue index and
  /// releases the artifact's active slot without losing its history.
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
