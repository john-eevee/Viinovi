import Foundation
import GRDB
import ViinoviCore

package struct Work: Sendable {
  package let owner: String
  package let run: UUID
  package let execution: UUID?
  package let name: String?
  package let revision: Revision
  package let target: UUID?
  package let inputs: PortFiles<ArtifactID>
  package let bound: PortFiles<WorkflowFile>
  package let completed: [String: WorkflowRun.Step]
  package let isLast: Bool
}

extension SQLiteArtifactRepository {
  package func claimWork() async throws -> Work? {
    try await queue.write { database in
      // A graph with only boundary edges needs finalization even without an executable step.
      guard
        let row = try Row.fetchOne(
          database,
          sql: """
            SELECT r.*, w.owner, w.definition, e.id AS execution, j.step
            FROM runs r JOIN workflows w ON r.workflow = w.id
            LEFT JOIN job_runs e ON e.run = r.id AND e.status = 'queued'
            LEFT JOIN jobs j ON j.id = e.job
            WHERE e.id IS NOT NULL OR (r.status = 'queued' AND NOT EXISTS (
              SELECT 1 FROM job_runs WHERE run = r.id))
            ORDER BY r.rowid, e.rowid LIMIT 1
            """)
      else { return nil }
      guard let run = UUID(uuidString: row["id"]) else { throw APIError.invalid }
      let execution = (row["execution"] as String?).flatMap(UUID.init(uuidString:))
      let now = Date().timeIntervalSince1970
      try database.execute(
        sql: """
          UPDATE runs SET status = 'running', started = COALESCE(started, ?) WHERE id = ?
          """, arguments: [now, run.uuidString])
      if let execution {
        try database.execute(
          sql: "UPDATE job_runs SET status = 'running', started = ? WHERE id = ?",
          arguments: [now, execution.uuidString])
      }
      let rows = try Row.fetchAll(
        database,
        sql: """
          SELECT j.step, e.result FROM job_runs e JOIN jobs j ON j.id = e.job
          WHERE e.run = ? AND e.status = 'succeeded'
          """, arguments: [run.uuidString])
      var completed: [String: WorkflowRun.Step] = [:]
      for step in rows { completed[step["step"]] = try decode(step["result"]) }
      let remaining = try Int.fetchOne(
        database,
        sql: """
          SELECT COUNT(*) FROM job_runs WHERE run = ? AND status != 'succeeded'
          """, arguments: [run.uuidString])
      return Work(
        owner: row["owner"], run: run, execution: execution, name: row["step"],
        revision: try decode(row["definition"]),
        target: (row["target"] as String?).flatMap(UUID.init(uuidString:)),
        inputs: try decode(row["inputs"]),
        bound: try (row["bound"] as Data?).map { try decode($0) } ?? [:], completed: completed,
        isLast: remaining == 1 || execution == nil)
    }
  }

  package func recordInputs(
    _ work: Work, bound: PortFiles<WorkflowFile>, incoming: [String: WorkflowHandoff]
  ) async throws {
    try await queue.write { database in
      guard let execution = work.execution else { return }
      try database.execute(
        sql: "UPDATE job_runs SET inputs = ? WHERE id = ? AND status = 'running'",
        arguments: [encode(incoming), execution.uuidString])
      guard database.changesCount == 1 else { throw CancellationError() }
      try database.execute(
        sql: "UPDATE runs SET bound = ? WHERE id = ?",
        arguments: [encode(bound), work.run.uuidString])
      let inputs = incoming.mapValues { $0.files.mapValues { $0.handle.id } }
      try recordUsage(inputs, run: work.run, execution: execution, role: "input", in: database)
    }
  }

  package func complete(
    _ work: Work, step: WorkflowRun.Step?, result: RunResult?, detail: String?
  ) async throws {
    try await queue.write { database in
      let now = Date().timeIntervalSince1970
      let run = work.run.uuidString
      if let execution = work.execution {
        let status = step == nil ? "failed" : "succeeded"
        try database.execute(
          sql: """
            UPDATE job_runs SET status = ?, result = ?, detail = ?, finished = ?
            WHERE id = ? AND status = 'running'
            """, arguments: [status, try step.map(encode), detail, now, execution.uuidString])
        guard database.changesCount == 1 else { return }
        if let step {
          let outputs = step.outputs.mapValues { $0.mapValues { $0.handle.id } }
          try recordUsage(
            outputs, run: work.run, execution: execution, role: "output", in: database)
          try database.execute(
            sql: """
              UPDATE job_runs SET status = 'queued' WHERE run = ? AND status = 'waiting'
              AND NOT EXISTS (
                SELECT 1 FROM dependencies d JOIN job_runs p ON p.id = d.parent
                WHERE d.child = job_runs.id AND p.status != 'succeeded'
              )
              """, arguments: [run])
        } else {
          try block(execution.uuidString, in: database)
        }
      }
      try settle(run, result: result, detail: detail, in: database)
    }
  }

  private func block(_ id: String, in database: Database) throws {
    try database.execute(
      sql: """
        WITH RECURSIVE descendants(id) AS (
          SELECT child FROM dependencies WHERE parent = ?
          UNION SELECT d.child FROM dependencies d JOIN descendants t ON t.id = d.parent
        )
        UPDATE job_runs SET status = 'blocked', blocked_by = ?, finished = ?
        WHERE id IN descendants AND finished IS NULL
        """, arguments: [id, id, Date().timeIntervalSince1970])
  }

  private func settle(
    _ run: String, result: RunResult?, detail: String?, in database: Database
  ) throws {
    let states = try String.fetchAll(
      database, sql: "SELECT status FROM job_runs WHERE run = ?",
      arguments: [run])
    if states.contains(where: { ["running", "queued", "waiting"].contains($0) }) { return }
    let status: String
    if states.contains("failed") || detail != nil {
      status = "failed"
    } else if states.contains("cancelled") {
      status = "cancelled"
    } else if result != nil {
      status = "succeeded"
    } else {
      throw APIError.invalid
    }
    let failure = try String.fetchOne(
      database,
      sql: """
        SELECT detail FROM job_runs WHERE run = ? AND status = 'failed' ORDER BY finished LIMIT 1
        """, arguments: [run])
    try database.execute(
      sql: """
        UPDATE runs SET status = ?, result = ?, detail = ?, finished = ?
        WHERE id = ? AND finished IS NULL
        """,
      arguments: [
        status, try result.map(encode), detail ?? failure, Date().timeIntervalSince1970, run,
      ])
    if database.changesCount == 1, let result, let id = UUID(uuidString: run) {
      let outputs = result.outputs.mapValues { $0.mapValues { $0.handle.id } }
      try recordUsage(outputs, run: id, execution: nil, role: "workflowOutput", in: database)
    }
  }

  package func cancelRun(_ id: UUID, execution: Bool) async throws -> String {
    try await queue.write { database in
      let row = try execution ? ownedExecution(id, in: database) : ownedRun(id, in: database)
      let run: String = execution ? row["run"] : row["id"]
      if row["status"] as String == "cancelled" { return run }
      guard row["finished"] as Double? == nil else { throw APIError.conflict }
      let now = Date().timeIntervalSince1970
      if execution {
        try database.execute(
          sql: "UPDATE job_runs SET status = 'cancelled', finished = ? WHERE id = ?",
          arguments: [now, id.uuidString])
        try block(id.uuidString, in: database)
        try settle(run, result: nil, detail: nil, in: database)
      } else {
        try database.execute(
          sql: """
            UPDATE job_runs SET status = 'cancelled', finished = ?
            WHERE run = ? AND finished IS NULL
            """, arguments: [now, run])
        try database.execute(
          sql: """
            UPDATE runs SET status = CASE WHEN EXISTS(
              SELECT 1 FROM job_runs WHERE run = ? AND status = 'failed'
            ) THEN 'failed' ELSE 'cancelled' END, finished = ? WHERE id = ?
            """, arguments: [run, now, run])
      }
      return run
    }
  }

  package func recoverWork() async throws {
    try await queue.write { database in
      let now = Date().timeIntervalSince1970
      let interrupted = try Row.fetchAll(
        database, sql: "SELECT id, run FROM job_runs WHERE status = 'running'")
      for row in interrupted {
        let id: String = row["id"]
        try database.execute(
          sql: """
            UPDATE job_runs SET status = 'failed', detail = 'Interrupted', finished = ? WHERE id = ?
            """, arguments: [now, id])
        try block(id, in: database)
        try settle(row["run"], result: nil, detail: "Interrupted", in: database)
      }
      try database.execute(
        sql: """
          UPDATE runs SET status = 'failed', detail = 'Interrupted', finished = ?
          WHERE status = 'running' AND NOT EXISTS (SELECT 1 FROM job_runs WHERE run = runs.id)
          """, arguments: [now])
    }
  }

  package func workerLock() throws -> Int32 { try acquireLock("workflow") }
}
