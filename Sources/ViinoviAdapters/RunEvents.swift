import Foundation
import GRDB
import ViinoviCore

package struct RunEvent: Encodable, Sendable {
  package let sequence: Int64
  let workflowID: String
  let runID: String
  let jobID: String?
  let jobRunID: String?
  let step: String?
  let status: String
  let blockedBy: String?
  let recordedAt: Date

  package var name: String { jobRunID == nil ? "run.status" : "job-run.status" }
}

package struct RunSnapshot: Encodable, Sendable {
  struct JobStatus: Encodable, Sendable {
    let jobID: String
    let jobRunID: String
    let step: String
    let status: String
    let blockedBy: String?
  }

  struct RunStatus: Encodable, Sendable {
    let workflowID: String
    let runID: String
    let status: String
    let jobs: [JobStatus]
  }

  let runs: [RunStatus]
}

package struct EventBatch: Sendable {
  package let cursor: Int64
  package let snapshot: RunSnapshot?
  package let events: [RunEvent]
  package let finished: Bool
  package let hasMore: Bool
}

extension SQLiteArtifactRepository {
  /// Subscribe before the first read. A commit during a read leaves a pending wakeup.
  package func observeRunEvents(
    _ continuation: AsyncThrowingStream<Void, Error>.Continuation
  ) -> @Sendable () -> Void {
    let observer = DatabaseRegionObservation(tracking: Table("run_events")).start(
      in: queue, onError: { continuation.finish(throwing: $0) },
      onChange: { _ in continuation.yield() })
    return { observer.cancel() }
  }

  package func pruneRunEvents(now: Date = Date()) async throws {
    let cutoff = now.addingTimeInterval(-Double(eventRetentionSeconds)).timeIntervalSince1970
    try await queue.write { database in
      try database.execute(sql: "DELETE FROM run_events WHERE recorded < ?", arguments: [cutoff])
    }
  }

  package func runEvents(
    run: UUID?, workflow: UUID?, after cursor: Int64?
  ) async throws -> EventBatch {
    try await queue.read { database in
      let finished = try checkScope(run: run, workflow: workflow, in: database)
      var filter = "owner = :owner"
      var args: StatementArguments = ["owner": owner]
      if let run {
        filter += " AND run = :run"
        args += ["run": run.uuidString]
      }
      if let workflow {
        filter += " AND workflow = :workflow"
        args += ["workflow": workflow.uuidString]
      }
      let latest =
        try Int64.fetchOne(
          database, sql: "SELECT MAX(sequence) FROM run_events WHERE " + filter, arguments: args)
        ?? 0
      if let cursor, try valid(cursor, filter: filter, args: args, in: database) {
        args += ["cursor": cursor]
        let rows = try Row.fetchAll(
          database,
          sql: """
            SELECT * FROM run_events WHERE \(filter) AND sequence > :cursor
            ORDER BY sequence LIMIT 100
            """, arguments: args)
        let events = rows.map { row in
          RunEvent(
            sequence: row["sequence"], workflowID: row["workflow"], runID: row["run"],
            jobID: row["job"], jobRunID: row["execution"], step: row["step"],
            status: row["status"], blockedBy: row["blocked_by"],
            recordedAt: Date(timeIntervalSince1970: row["recorded"]))
        }
        let next = events.last?.sequence ?? cursor
        return EventBatch(
          cursor: next, snapshot: nil, events: events, finished: finished && next >= latest,
          hasMore: next < latest)
      }
      let snapshot = try snapshot(run: run, workflow: workflow, in: database)
      return EventBatch(
        cursor: latest, snapshot: snapshot, events: [], finished: finished, hasMore: false)
    }
  }

  private func valid(
    _ cursor: Int64, filter: String, args: StatementArguments, in database: Database
  ) throws -> Bool {
    if cursor == 0 {
      // The first subscriber may have joined before the first run was submitted.
      let first = try Int64.fetchOne(database, sql: "SELECT MIN(sequence) FROM run_events")
      return first == 1 || first == nil
    }
    return try Bool.fetchOne(
      database, sql: "SELECT EXISTS(SELECT 1 FROM run_events WHERE \(filter) AND sequence = :id)",
      arguments: args + ["id": cursor]) == true
  }

  private func checkScope(run: UUID?, workflow: UUID?, in database: Database) throws -> Bool {
    if let run {
      let row = try ownedRun(run, in: database)
      return row["finished"] as Double? != nil
    }
    if let workflow {
      let exists = try Bool.fetchOne(
        database, sql: "SELECT EXISTS(SELECT 1 FROM workflows WHERE owner = ? AND id = ?)",
        arguments: [owner, workflow.uuidString])
      guard exists == true else { throw APIError.missing }
    }
    return false
  }

  private func snapshot(
    run: UUID?, workflow: UUID?, in database: Database
  ) throws -> RunSnapshot {
    let rows = try Row.fetchAll(
      database,
      sql: """
        SELECT r.id, r.workflow, r.status FROM runs r JOIN workflows w ON r.workflow = w.id
        WHERE w.owner = :owner AND (:workflow IS NULL OR r.workflow = :workflow)
          AND ((:run IS NULL AND r.finished IS NULL) OR r.id = :run)
        ORDER BY r.rowid
        """,
      arguments: [
        "owner": owner, "workflow": workflow?.uuidString, "run": run?.uuidString,
      ])
    let runs = try rows.map { row in
      let id: String = row["id"]
      let jobs = try Row.fetchAll(
        database,
        sql: """
          SELECT e.id, e.job, j.step, e.status, e.blocked_by FROM job_runs e
          JOIN jobs j ON j.id = e.job WHERE e.run = ? ORDER BY e.rowid
          """, arguments: [id])
      return RunSnapshot.RunStatus(
        workflowID: row["workflow"], runID: id, status: row["status"],
        jobs: jobs.map {
          RunSnapshot.JobStatus(
            jobID: $0["job"], jobRunID: $0["id"], step: $0["step"], status: $0["status"],
            blockedBy: $0["blocked_by"])
        })
    }
    return RunSnapshot(runs: runs)
  }
}
