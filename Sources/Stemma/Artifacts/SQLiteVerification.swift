import Foundation
import GRDB

extension SQLiteArtifactRepository {
  /// Request rows reference immutable inputs. The job envelope is reconstructed on
  /// delivery, so later integrity changes cannot alter a worker's comparison target.
  func requestVerification(
    _ record: ArtifactRecord, at now: Date, in database: Database
  ) throws -> VerificationRequest {
    guard let reference = record.fingerprint else {
      throw ArtifactCatalogError.missingReference(record.id)
    }
    if let existing = try Data.fetchOne(
      database,
      sql: "SELECT id FROM verification_requests WHERE artifact_id = ? AND finished_at IS NULL",
      arguments: [encode(record.id)]
    ) {
      return .existing(try decode(existing))
    }
    let job = FingerprintJob(
      id: FingerprintJobID(), artifact: record.handle, reference: reference,
      storageChecksum: record.registration.storageChecksum, createdAt: now
    )
    try database.execute(
      sql: "INSERT INTO verification_requests(id, artifact_id, created_at) VALUES (?, ?, ?)",
      arguments: [encode(job.id), encode(record.id), encode(now)]
    )
    return .created(job)
  }

  private struct Request {
    let job: FingerprintJob
    let token: UUID?
  }

  private func readRequest(_ row: Row) throws -> Request {
    let record = try artifact(decode(row["artifact_id"]), from: row)
    guard let reference = record.fingerprint else { throw ArtifactCatalogError.invalidCatalogState }
    let token: UUID? = try (row["claim"] as Data?).map { try decode($0) }
    var job = FingerprintJob(
      id: try decode(row["id"]), artifact: record.handle, reference: reference,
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
           a.registration, a.registered_at, a.integrity, f.reference
    FROM verification_requests AS r
    JOIN artifacts AS a ON a.id = r.artifact_id
    JOIN fingerprint_references AS f ON f.artifact_id = r.artifact_id
    """
  }

  private func request(_ id: FingerprintJobID, in database: Database) throws -> Request {
    guard
      let row = try Row.fetchOne(
        database, sql: requestQuery + " WHERE r.id = ?", arguments: [encode(id)]
      )
    else { throw ArtifactCatalogError.unknownJob(id) }
    return try readRequest(row)
  }

  func job(_ id: FingerprintJobID) async throws -> FingerprintJob {
    try await queue.read { try request(id, in: $0).job }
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
      let stored = try request(job.id, in: database).job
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
    let stored = try request(id, in: database)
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
      let now = Date()
      var job = claim.job
      job.status = status
      job.finishedAt = now
      try database.execute(
        sql: """
          UPDATE verification_requests SET claim = NULL, outcome = ?, finished_at = ?
          WHERE id = ?
          """, arguments: [encode(status), encode(now), encode(job.id)]
      )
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
}
