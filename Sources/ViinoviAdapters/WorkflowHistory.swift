import Foundation
import GRDB
import ViinoviCore

extension SQLiteArtifactRepository {
  private var runSQL: String {
    """
    SELECT r.rowid, r.* FROM runs r JOIN workflows w ON w.id = r.workflow WHERE w.owner = ?
    """
  }

  private var executionSQL: String {
    """
    SELECT e.rowid, e.*, j.step FROM job_runs e
    JOIN jobs j ON j.id = e.job JOIN workflows w ON w.id = j.workflow WHERE w.owner = ?
    """
  }

  private func report(_ row: Row, in database: Database) throws -> ExecutionReport {
    let id: String = row["id"]
    let dependencies = try String.fetchAll(
      database,
      sql: """
        SELECT parent FROM dependencies WHERE child = ? ORDER BY parent
        """, arguments: [id])
    return ExecutionReport(
      jobRunID: id, jobID: row["job"], step: row["step"], runID: row["run"],
      status: row["status"], createdAt: Date(timeIntervalSince1970: row["created"]),
      startedAt: (row["started"] as Double?).map(Date.init(timeIntervalSince1970:)),
      finishedAt: (row["finished"] as Double?).map(Date.init(timeIntervalSince1970:)),
      detail: row["detail"], blockedBy: row["blocked_by"], dependencies: dependencies,
      inputs: try (row["inputs"] as Data?).map { try decode($0) })
  }

  private func runReport(_ row: Row, in database: Database) throws -> RunReport {
    let id: String = row["id"]
    let rows = try Row.fetchAll(
      database, sql: executionSQL + " AND e.run = ? ORDER BY e.rowid",
      arguments: [owner, id])
    let inputs: PortFiles<ArtifactID> = try decode(row["inputs"])
    return RunReport(
      runID: id, workflowID: row["workflow"], targetJobID: row["target"],
      status: row["status"], createdAt: Date(timeIntervalSince1970: row["created"]),
      startedAt: (row["started"] as Double?).map(Date.init(timeIntervalSince1970:)),
      finishedAt: (row["finished"] as Double?).map(Date.init(timeIntervalSince1970:)),
      detail: row["detail"], inputs: inputs.mapValues { $0.mapValues(\.rawValue) },
      jobs: try rows.map { try report($0, in: database) })
  }

  package func runs(
    workflow: UUID?, target: UUID?, status: String?, page: Page
  ) async throws -> Listing<RunReport> {
    try await queue.read { database in
      let rows = try Row.fetchAll(
        database,
        sql: runSQL + " " + """
          AND (? IS NULL OR r.workflow = ?) AND (? IS NULL OR r.target = ?)
          AND (? IS NULL OR r.status = ?) AND r.rowid < ? ORDER BY r.rowid DESC LIMIT ?
          """,
        arguments: [
          owner, workflow?.uuidString, workflow?.uuidString, target?.uuidString,
          target?.uuidString, status, status, page.before, page.limit + 1,
        ])
      return try Listing(rows.map { ($0["rowid"], try runReport($0, in: database)) }, page: page)
    }
  }

  package func executions(job: UUID, status: String?, page: Page) async throws -> Listing<
    ExecutionReport
  > {
    _ = try await self.job(job)
    return try await queue.read { database in
      let rows = try Row.fetchAll(
        database,
        sql: executionSQL + " " + """
          AND e.job = ? AND (? IS NULL OR e.status = ?) AND e.rowid < ?
          ORDER BY e.rowid DESC LIMIT ?
          """, arguments: [owner, job.uuidString, status, status, page.before, page.limit + 1])
      return try Listing(rows.map { ($0["rowid"], try report($0, in: database)) }, page: page)
    }
  }

  func ownedRun(_ id: UUID, in database: Database) throws -> Row {
    guard
      let row = try Row.fetchOne(
        database, sql: runSQL + " AND r.id = ?",
        arguments: [owner, id.uuidString])
    else { throw APIError.missing }
    return row
  }

  func ownedExecution(_ id: UUID, in database: Database) throws -> Row {
    guard
      let row = try Row.fetchOne(
        database, sql: executionSQL + " AND e.id = ?",
        arguments: [owner, id.uuidString])
    else { throw APIError.missing }
    return row
  }

  package func runReport(_ id: UUID) async throws -> RunReport {
    try await queue.read { database in try runReport(ownedRun(id, in: database), in: database) }
  }

  package func executionReport(_ id: UUID) async throws -> ExecutionReport {
    try await queue.read { database in try report(ownedExecution(id, in: database), in: database) }
  }

  package func result<Value: Codable & Sendable>(
    _ id: UUID, execution: Bool, as type: Value.Type
  ) async throws -> Value {
    try await queue.read { database in
      let row = try execution ? ownedExecution(id, in: database) : ownedRun(id, in: database)
      guard row["status"] as String == "succeeded", let bytes: Data = row["result"]
      else { throw APIError.conflict }
      return try decode(bytes)
    }
  }
}
