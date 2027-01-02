import AsyncHTTPClient
import Foundation
import HTTPTypes
import HummingbirdTesting
import Testing

@testable import ViinoviAdapters
@testable import ViinoviCore
@testable import ViinoviServer

@Suite("Run event streams")
struct RunEventTests {
  private func enqueue(_ repo: SQLiteArtifactRepository) async throws -> RunReceipt {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let module = root.appendingPathComponent("Examples/workflow.pkl")
    let definition = try await WorkflowDefinition.load(path: module.path)
    let revision = Revision(
      definition: definition, programs: try await definition.resolvePrograms(at: module))
    try await repo.submit(revision)
    let asset = try await repo.register(registration())
    return try await repo.enqueue(
      revision: revision, target: nil, selected: revision.selection(target: nil),
      inputs: ["raw": ["a.fa": asset]])
  }

  @Test func snapshotsReplayAndRecovery() async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = try s3TestEnvironment(in: directory)
    let path = directory.appendingPathComponent("catalog.sqlite").path
    let repo = try SQLiteArtifactRepository(path: path, legacyOwner: TestIdentity.owner)
    let receipt = try await enqueue(repo)
    let id = receipt.runID
    let first = try await repo.runEvents(run: id, workflow: nil, after: nil)
    #expect(first.snapshot?.runs.first?.jobs.map(\.status) == ["queued", "waiting", "waiting"])
    _ = try await repo.claimWork()
    let reopened = try SQLiteArtifactRepository(path: path, legacyOwner: TestIdentity.owner)
    try await reopened.recoverWork()
    let changes = try await reopened.runEvents(run: id, workflow: nil, after: first.cursor)
    #expect(
      changes.events.map(\.status) == [
        "running", "running", "failed", "blocked", "blocked", "failed",
      ])
    #expect(changes.finished)
    let app = try await makeApplication(environment: settings, identityFetch: TestIdentity.fetch)
    try await app.test(.router) { client in
      let path = "/runs/\(id)/events"
      var headers = try await TestIdentity.headers()
      let snapshot = try await client.execute(uri: path, method: .get, headers: headers)
      #expect(snapshot.headers[.contentType] == "text/event-stream; charset=utf-8")
      #expect(snapshot.headers[.cacheControl] == "no-store")
      #expect(String(buffer: snapshot.body).contains("event: snapshot\n"))
      let lastID = try #require(HTTPField.Name("Last-Event-ID"))
      headers[lastID] = String(first.cursor)
      let replay = try await client.execute(uri: path, method: .get, headers: headers)
      let body = String(buffer: replay.body)
      #expect(!body.contains("event: snapshot"))
      #expect(body.contains("event: job-run.status"))
      #expect(body.contains("id: \(changes.cursor)\nevent: run.status"))
      headers[lastID] = String(changes.cursor)
      let done = try await client.execute(uri: path, method: .get, headers: headers)
      #expect(done.status == .noContent)
      headers[lastID] = "invalid"
      let bad = try await client.execute(uri: path, method: .get, headers: headers)
      #expect(bad.status == .badRequest)
      let denied = try await client.execute(
        uri: path, method: .get, headers: try await TestIdentity.headers("bob"))
      #expect(denied.status == .notFound)
    }
  }

  @Test func cleanupUsesConfiguredRetention() async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("catalog.sqlite").path
    let reopened = try SQLiteArtifactRepository(path: path, legacyOwner: TestIdentity.owner)
    let id = try await enqueue(reopened).runID
    let first = try await reopened.runEvents(run: id, workflow: nil, after: nil)
    _ = try await reopened.cancelRun(id, execution: false)
    let shortRetention = try SQLiteArtifactRepository(
      path: path, legacyOwner: TestIdentity.owner, eventRetentionSeconds: 3600)
    let now = Date()
    try await shortRetention.pruneRunEvents(now: now.addingTimeInterval(1800))
    let retained = try await reopened.runEvents(run: id, workflow: nil, after: first.cursor)
    #expect(retained.events.last?.status == "cancelled")
    try await shortRetention.pruneRunEvents(now: now.addingTimeInterval(7200))
    let stale = try await reopened.runEvents(run: id, workflow: nil, after: first.cursor)
    #expect(stale.snapshot?.runs.first?.status == "cancelled")
  }

  @Test func ownerStreamReceivesCommittedChangesOnly() async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = try s3TestEnvironment(in: directory)
    let repo = try SQLiteArtifactRepository(
      path: directory.appendingPathComponent("catalog.sqlite").path, legacyOwner: TestIdentity.owner
    )
    let own = try await enqueue(repo)
    let otherRun = try await enqueue(repo)
    let foreign = try await enqueue(repo.scoped(to: "other"))
    let app = try await makeApplication(environment: settings, identityFetch: TestIdentity.fetch)
    try await app.test(.live) { client in
      let port = try #require(client.port)
      let headers = try await TestIdentity.headers()
      var request = HTTPClientRequest(url: "http://localhost:\(port)/runs/events")
      request.headers.add(name: "Authorization", value: try #require(headers[.authorization]))
      let response = try await HTTPClient.shared.execute(request, timeout: .seconds(5))
      #expect(response.status == .ok)
      var iterator = response.body.makeAsyncIterator()
      let initial = try #require(try await iterator.next())
      let snapshot = String(buffer: initial)
      #expect(snapshot.contains(own.runID.uuidString))
      #expect(snapshot.contains(otherRun.runID.uuidString))
      #expect(!snapshot.contains(foreign.runID.uuidString))
      let cancelled = try await client.execute(
        uri: "/runs/\(own.runID)", method: .delete, headers: headers)
      #expect(cancelled.status == .noContent)
      var updates = ""
      while !updates.contains("event: run.status") {
        let chunk = try #require(try await iterator.next())
        updates += String(buffer: chunk)
      }
      #expect(updates.contains("event: job-run.status"))
      #expect(updates.contains("cancelled"))
      #expect(!updates.contains(foreign.runID.uuidString))
    }
  }

  @Test func workflowFilterAndTokenExpiry() async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = try s3TestEnvironment(in: directory)
    let repo = try SQLiteArtifactRepository(
      path: directory.appendingPathComponent("catalog.sqlite").path, legacyOwner: TestIdentity.owner
    )
    let own = try await enqueue(repo)
    let other = try await enqueue(repo)
    let workflow = try await repo.runReport(own.runID).workflowID
    let app = try await makeApplication(environment: settings, identityFetch: TestIdentity.fetch)
    try await app.test(.router) { client in
      let path = "/runs/events?workflowID=\(workflow)"
      let denied = try await client.execute(
        uri: path, method: .get, headers: try await TestIdentity.headers("bob"))
      #expect(denied.status == .notFound)
      let response = try await client.execute(
        uri: path, method: .get, headers: try await TestIdentity.headers(expires: 2))
      let body = String(buffer: response.body)
      #expect(body.contains(own.runID.uuidString))
      #expect(!body.contains(other.runID.uuidString))
    }
  }
}
