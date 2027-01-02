import Foundation
import GRDB
import ViinoviCore

package struct Job: Encodable, Sendable {
  let jobID: String
  let workflowID: String
  let step: String
  let definition: WorkflowDefinition.Step
  let upstream: [UUID]
  let downstream: [UUID]
  let latestStatus: String?
}

package struct RunReceipt: Encodable, Sendable {
  let runID: UUID
  let jobRuns: [String: UUID]
  var statusURL: String { "/runs/\(runID)" }

  enum CodingKeys: String, CodingKey { case runID, jobRuns, statusURL }
  package func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(runID, forKey: .runID)
    try container.encode(jobRuns, forKey: .jobRuns)
    try container.encode(statusURL, forKey: .statusURL)
  }
}

package struct RunReport: Encodable, Sendable {
  let runID: String
  let workflowID: String
  let targetJobID: String?
  let status: String
  let createdAt: Date
  let startedAt: Date?
  let finishedAt: Date?
  let detail: String?
  let inputs: [String: [String: UUID]]
  let jobs: [ExecutionReport]
}

package struct ExecutionReport: Encodable, Sendable {
  let jobRunID: String
  let jobID: String
  let step: String
  let runID: String
  let status: String
  let createdAt: Date
  let startedAt: Date?
  let finishedAt: Date?
  let detail: String?
  let blockedBy: String?
  let dependencies: [String]
  let inputs: [String: WorkflowHandoff]?
}

extension SQLiteArtifactRepository {
  package func submit(_ revision: Revision) async throws {
    try await queue.write { database in
      try database.execute(
        sql: "INSERT INTO workflows(id, owner, definition) VALUES (?, ?, ?)",
        arguments: [revision.workflowID.uuidString, owner, encode(revision)])
      for (step, id) in revision.jobs.sorted(by: { $0.key < $1.key }) {
        try database.execute(
          sql: "INSERT INTO jobs(id, workflow, step) VALUES (?, ?, ?)",
          arguments: [id.uuidString, revision.workflowID.uuidString, step])
      }
    }
  }

  package func revision(_ id: UUID, job: Bool = false) async throws -> Revision {
    try await queue.read { database in
      let sql =
        job
        ? """
        SELECT definition FROM workflows w JOIN jobs j ON j.workflow = w.id
        WHERE j.id = ? AND w.owner = ?
        """
        : "SELECT definition FROM workflows WHERE id = ? AND owner = ?"
      guard let bytes = try Data.fetchOne(database, sql: sql, arguments: [id.uuidString, owner])
      else { throw APIError.missing }
      return try decode(bytes)
    }
  }

  package func workflows(page: Page) async throws -> Listing<Revision> {
    try await queue.read { database in
      let rows = try Row.fetchAll(
        database,
        sql: """
          SELECT rowid, definition FROM workflows WHERE owner = ? AND rowid < ?
          ORDER BY rowid DESC LIMIT ?
          """, arguments: [owner, page.before, page.limit + 1])
      return try Listing(rows.map { ($0["rowid"], try decode($0["definition"])) }, page: page)
    }
  }

  private func jobReport(_ row: Row) throws -> Job {
    let revision: Revision = try decode(row["definition"])
    let step: String = row["step"]
    guard let definition = revision.definition.steps[step] else { throw APIError.invalid }
    let edges = revision.definition.edges
    let upstream = Set(
      edges.compactMap {
        $0.destination.node == step ? revision.jobs[$0.source.node] : nil
      })
    let downstream = Set(
      edges.compactMap {
        $0.source.node == step ? revision.jobs[$0.destination.node] : nil
      })
    return Job(
      jobID: row["id"], workflowID: row["workflow"], step: step, definition: definition,
      upstream: upstream.sorted(), downstream: downstream.sorted(), latestStatus: row["latest"])
  }

  private var jobsSQL: String {
    """
    SELECT j.rowid, j.*, w.definition,
      (SELECT status FROM job_runs WHERE job = j.id ORDER BY rowid DESC LIMIT 1) AS latest
    FROM jobs j JOIN workflows w ON j.workflow = w.id WHERE w.owner = ?
    """
  }

  package func job(_ id: UUID) async throws -> Job {
    try await queue.read { database in
      guard
        let row = try Row.fetchOne(
          database, sql: jobsSQL + " AND j.id = ?",
          arguments: [owner, id.uuidString])
      else { throw APIError.missing }
      return try jobReport(row)
    }
  }

  package func jobs(workflow: UUID?, page: Page) async throws -> Listing<Job> {
    try await queue.read { database in
      let rows = try Row.fetchAll(
        database,
        sql: jobsSQL + " " + """
          AND (? IS NULL OR j.workflow = ?) AND j.rowid < ? ORDER BY j.rowid DESC LIMIT ?
          """,
        arguments: [owner, workflow?.uuidString, workflow?.uuidString, page.before, page.limit + 1])
      return try Listing(rows.map { ($0["rowid"], try jobReport($0)) }, page: page)
    }
  }

  package func enqueue(
    revision: Revision, target: UUID?, selected: Set<String>, inputs: PortFiles<ArtifactID>
  ) async throws -> RunReceipt {
    let id = UUID()
    let executions = Dictionary(uniqueKeysWithValues: selected.map { ($0, UUID()) })
    let waiting = Set(
      revision.definition.edges.compactMap { edge in
        selected.contains(edge.source.node) ? edge.destination.node : nil
      })
    let now = Date().timeIntervalSince1970
    return try await queue.write { database in
      for files in inputs.values {
        for asset in files.values {
          try requireAsset(asset, in: database)
          _ = try usable(asset, in: database)
        }
      }
      try database.execute(
        sql: """
          INSERT INTO runs(id, workflow, target, inputs, status, created)
          VALUES (?, ?, ?, ?, 'queued', ?)
          """,
        arguments: [
          id.uuidString, revision.workflowID.uuidString, target?.uuidString,
          encode(inputs), now,
        ])
      try recordUsage(inputs, run: id, execution: nil, role: "workflowInput", in: database)
      var ids: [String: UUID] = [:]
      for name in selected.sorted() {
        guard let job = revision.jobs[name], let execution = executions[name] else {
          throw APIError.invalid
        }
        ids[job.uuidString] = execution
        try database.execute(
          sql: """
            INSERT INTO job_runs(id, run, job, status, created) VALUES (?, ?, ?, ?, ?)
            """,
          arguments: [
            execution.uuidString, id.uuidString, job.uuidString,
            waiting.contains(name) ? "waiting" : "queued", now,
          ])
      }
      for edge in revision.definition.edges {
        guard let parent = executions[edge.source.node],
          let child = executions[edge.destination.node]
        else { continue }
        try database.execute(
          sql: "INSERT OR IGNORE INTO dependencies(parent, child) VALUES (?, ?)",
          arguments: [parent.uuidString, child.uuidString])
      }
      return RunReceipt(runID: id, jobRuns: ids)
    }
  }

  func recordUsage(
    _ files: PortFiles<ArtifactID>, run: UUID, execution: UUID?, role: String, in database: Database
  ) throws {
    for (port, members) in files {
      for (name, asset) in members {
        try database.execute(
          sql: """
            INSERT INTO asset_usage(asset, run, execution, role, port, name)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
          arguments: [encode(asset), run.uuidString, execution?.uuidString, role, port, name])
      }
    }
  }
}
