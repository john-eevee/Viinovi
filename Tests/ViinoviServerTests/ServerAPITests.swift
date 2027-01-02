import Crypto
import Foundation
import Hummingbird
import HummingbirdTesting
import Testing

@testable import ViinoviAdapters
@testable import ViinoviCore
@testable import ViinoviServer

@Suite("Authenticated server API")
struct ServerAPITests {
  private struct Submission: Decodable {
    let workflowID: UUID
    let jobs: [String: UUID]
  }

  private struct Receipt: Decodable {
    let runID: UUID
    let jobRuns: [String: UUID]
  }

  private struct Status: Decodable {
    let status: String
    let detail: String?
  }

  private struct Result: Decodable {
    let result: RunResult
  }

  private struct History: Decodable {
    let items: [Status]
  }

  private func read<T: Decodable>(_ type: T.Type, _ response: TestResponse) throws -> T {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(type, from: Data(response.body.readableBytesView))
  }

  private func bundle(_ files: [String: String]) throws -> ByteBuffer {
    struct Request: Encodable {
      let entrypoint = "workflow.pkl"
      let files: [String: String]
    }
    return ByteBuffer(bytes: try JSONEncoder().encode(Request(files: files)))
  }

  private func example() throws -> ByteBuffer {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let workflow = try String(
      contentsOf: root.appendingPathComponent("Examples/workflow.pkl"), encoding: .utf8)
    return try bundle([
      "workflow.pkl": workflow.replacingOccurrences(of: "../Config/workflow/", with: "schema/"),
      "schema/Workflow.pkl": String(
        contentsOf: root.appendingPathComponent("Config/workflow/Workflow.pkl"), encoding: .utf8),
      "clean.sh": String(
        contentsOf: root.appendingPathComponent("Examples/clean.sh"), encoding: .utf8),
    ])
  }

  private func wait(_ client: some TestClientProtocol, id: UUID) async throws -> Status {
    let deadline = ContinuousClock.now + .seconds(90)
    while ContinuousClock.now < deadline {
      let response = try await client.execute(
        uri: "/runs/\(id)", method: .get,
        headers: try await TestIdentity.headers())
      try #require(response.status == .ok)
      let status = try read(Status.self, response)
      if !["running", "queued"].contains(status.status) { return status }
      try await Task.sleep(for: .milliseconds(50))
    }
    throw APIError.unavailable
  }

  @Test func rejectsInvalidIdentityAndImports() async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = try s3TestEnvironment(in: directory)
    let app = try await makeApplication(environment: settings, identityFetch: TestIdentity.fetch)
    try await app.test(.router) { client in
      let credentials: [HTTPFields] = try await [
        [:], TestIdentity.headers(audience: "elsewhere"), TestIdentity.headers(type: "JWT"),
        TestIdentity.headers(expires: -1), TestIdentity.headers(issuer: "https://other.example"),
      ]
      for headers in credentials {
        let response = try await client.execute(uri: "/artifacts", method: .get, headers: headers)
        #expect(response.status == .unauthorized)
      }
      let headers = try await TestIdentity.headers()
      for source in ["amends \"/etc/passwd\"", "amends \"../outside.pkl\""] {
        let response = try await client.execute(
          uri: "/workflows", method: .post, headers: headers,
          body: try bundle(["workflow.pkl": source]))
        #expect(response.status == .unprocessableContent)
      }
      let response = try await client.execute(
        uri: "/workflows", method: .post, headers: headers,
        body: try bundle(["workflow.pkl": "", "../outside.pkl": ""]))
      #expect(response.status == .unprocessableContent)
    }
  }

  @Test func graphHistoryAndTargetedRun() async throws {
    try await graph(guest: false)
  }

  #if os(Linux) && arch(x86_64)
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VIINOVI_VIRTIOFS_SMOKE"] == "1"))
    func virtioFSSmokeThroughHTTP() async throws {
      try await graph(guest: true)
    }
  #endif

  private func configureGuest(settings: [String: String], directory: URL) throws {
    let environment = ProcessInfo.processInfo.environment
    let kernel = try #require(environment["VIINOVI_VM_KERNEL"])
    let daemon = try #require(environment["VIINOVI_VIRTIOFSD"])
    let archive = URL(fileURLWithPath: ".build/virtiofs-smoke.cpio.gz").path
    let config = URL(fileURLWithPath: try #require(settings["VIINOVI_CONFIG"]))
    let module = try String(contentsOf: config, encoding: .utf8)
    let runner = """
      runner = new Runner {
        qemu = "/usr/bin/qemu-system-x86_64"
        virtiofsd = "\(daemon)"
        workspace = "\(directory.path)"
        local guest = new PreparedImage {
          kernel = "\(kernel)"
          initramfs = "\(archive)"
        }
        images { ["images/analysis.img"] = guest }
        builds { ["build/reporting.pkl"] = guest }
      }
      """
    try (module + "\n" + runner).write(to: config, atomically: true, encoding: .utf8)
  }

  private func runGraph(
    _ client: some TestClientProtocol, asset: ArtifactID, guest: Bool, headers: HTTPFields
  ) async throws -> Submission {
    let uploaded = try await client.execute(
      uri: "/workflows", method: .post, headers: headers,
      body: try example())
    try #require(uploaded.status == .created)
    let submission = try read(Submission.self, uploaded)
    let stats = try #require(submission.jobs["stats"])
    var files = ["a.fa": asset.rawValue]
    if guest { files["b.fa"] = asset.rawValue }
    let input = ByteBuffer(bytes: try JSONEncoder().encode(["inputs": ["raw": files]]))
    let full = try await client.execute(
      uri: "/workflows/\(submission.workflowID)/runs",
      method: .post, headers: headers, body: input)
    try #require(full.status == .accepted)
    let first = try read(Receipt.self, full)
    let status = try await wait(client, id: first.runID)
    try #require(status.status == "succeeded", "\(status.detail ?? "")")
    let targeted = try await client.execute(
      uri: "/jobs/\(stats)/runs", method: .post,
      headers: headers, body: input)
    let second = try read(Receipt.self, targeted)
    #expect(second.jobRuns.count == 2)
    #expect(first.jobRuns[stats.uuidString] != second.jobRuns[stats.uuidString])
    let secondStatus = try await wait(client, id: second.runID)
    try #require(secondStatus.status == "succeeded", "\(secondStatus.detail ?? "")")
    let response = try await client.execute(
      uri: "/runs/\(second.runID)/result", method: .get,
      headers: headers)
    let result = try read(Result.self, response).result
    #expect(result.steps["report"] == nil)
    let output = try #require(result.outputs["table"]?["table"])
    let download = try await client.execute(
      uri: "/artifacts/\(output.handle.id.rawValue)/content",
      method: .get, headers: headers)
    let expected = guest ? "count\n2\n" : "count\n1\n"
    #expect(Data(download.body.readableBytesView) == Data(expected.utf8))
    return submission
  }

  private func graph(guest: Bool) async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = try s3TestEnvironment(in: directory)
    let bytes = Data(">raw\nACGT\n".utf8)
    let bucket = FingerprintBucket(objects: ["artifacts/input": bytes])
    let executor = SequenceExecutor(bucket: bucket, cleaned: Data(">clean\nACGT\n".utf8))
    let repo = try SQLiteArtifactRepository(
      path: directory.appendingPathComponent("catalog.sqlite").path,
      legacyOwner: TestIdentity.owner)
    let location = ArtifactLocation(
      storage: "http://127.0.0.1:9000/research", key: "artifacts/input",
      revision: .version("source"))
    let blob = ArtifactBlob(
      location: location,
      digest: ArtifactDigest(algorithm: "sha256", bytes: Data(SHA256.hash(data: bytes))),
      byteCount: UInt64(bytes.count))
    let asset = try await repo.register(
      ArtifactRegistration(blob: blob, originalName: nil, storageChecksum: nil, fingerprint: nil))
    if guest { try configureGuest(settings: settings, directory: directory) }
    let transport = WorkflowOrchestratorTests().testBucket(bucket, rejectPut: false)
    let app = try await makeApplication(
      environment: settings, identityFetch: TestIdentity.fetch,
      testExecutor: guest ? nil : executor, execute: transport)
    let headers = try await TestIdentity.headers()
    let submission = try await app.test(.live) { client in
      let submission = try await runGraph(client, asset: asset, guest: guest, headers: headers)
      if !guest {
        #expect(await executor.calls == ["clean", "stats", "report", "clean", "stats"])
      }
      return submission
    }
    try await verifyHistory(settings, bucket: bucket, submission: submission, asset: asset)
  }

  private func verifyHistory(
    _ settings: [String: String], bucket: FingerprintBucket, submission: Submission,
    asset: ArtifactID
  ) async throws {
    let headers = try await TestIdentity.headers()
    let reopened = try await makeApplication(
      environment: settings, identityFetch: TestIdentity.fetch,
      execute: bucket.execute)
    try await reopened.test(.router) { client in
      let stats = try #require(submission.jobs["stats"])
      let history = try await client.execute(
        uri: "/jobs/\(stats)/runs", method: .get, headers: headers)
      #expect(try read(History.self, history).items.count == 2)
      for path in [
        "/jobs?limit=1", "/runs?limit=1", "/workflows", "/fingerprint-jobs",
        "/artifacts?limit=1", "/artifacts/\(asset.rawValue)/usage",
      ] {
        let response = try await client.execute(uri: path, method: .get, headers: headers)
        #expect(response.status == .ok)
      }
      let other = try await client.execute(
        uri: "/jobs/\(stats)/runs", method: .get,
        headers: try await TestIdentity.headers("bob"))
      #expect(other.status == .notFound)
    }
  }

}

@Suite("Job and asset lifecycle")
struct LifecycleTests {
  @Test func recoveryBlocksOnlyDescendantsAndFencesLateCompletion() async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("catalog.sqlite").path
    let repo = try SQLiteArtifactRepository(path: path, legacyOwner: TestIdentity.owner)
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let pathURL = root.appendingPathComponent("Examples/workflow.pkl")
    let definition = try await WorkflowDefinition.load(path: pathURL.path)
    let revision = Revision(
      definition: definition, programs: try await definition.resolvePrograms(at: pathURL))
    try await repo.submit(revision)
    let asset = try await repo.register(registration())
    let inputs = ["raw": ["a.fa": asset]]
    let selected = try revision.selection(target: nil)
    let first = try await repo.enqueue(
      revision: revision, target: nil, selected: selected, inputs: inputs)
    let second = try await repo.enqueue(
      revision: revision, target: nil, selected: selected, inputs: inputs)
    let work = try #require(try await repo.claimWork())
    #expect(work.name == "clean")
    await #expect(throws: APIError.conflict) { try await repo.scheduleDeletion(asset, grace: 60) }
    let reopened = try SQLiteArtifactRepository(path: path, legacyOwner: TestIdentity.owner)
    try await reopened.recoverWork()
    let report = try await reopened.runReport(first.runID)
    #expect(report.status == "failed")
    #expect(report.jobs.filter { $0.status == "blocked" }.count == 2)
    #expect(report.jobs.filter { $0.blockedBy == work.execution?.uuidString }.count == 2)
    let next = try #require(try await reopened.claimWork())
    #expect(next.run == second.runID)
    let id = try #require(next.execution)
    _ = try await reopened.cancelRun(id, execution: true)
    _ = try await reopened.cancelRun(id, execution: true)
    try await reopened.complete(next, step: nil, result: nil, detail: "Late error")
    #expect(try await reopened.runReport(second.runID).status == "cancelled")
    #expect(try await reopened.executionReport(id).status == "cancelled")
    #expect(try await reopened.claimWork() == nil)
  }

  @Test func ownerDeletionAndSharedCleanup() async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = try s3TestEnvironment(in: directory)
    let repo = try SQLiteArtifactRepository(
      path: directory.appendingPathComponent("catalog.sqlite").path,
      legacyOwner: TestIdentity.owner)
    let other = repo.scoped(to: "other")
    let first = try await repo.register(registration())
    let second = try await other.register(registration())
    let app = try await makeApplication(environment: settings, identityFetch: TestIdentity.fetch)
    try await app.test(.router) { client in
      let path = "/artifacts/\(first.rawValue)"
      let denied = try await client.execute(
        uri: path, method: .delete, headers: try await TestIdentity.headers("bob"))
      #expect(denied.status == .notFound)
      let headers = try await TestIdentity.headers()
      let deletion = try await client.execute(uri: path, method: .delete, headers: headers)
      #expect(deletion.status == .accepted)
      let repeatDelete = try await client.execute(uri: path, method: .delete, headers: headers)
      #expect(repeatDelete.body == deletion.body)
      let blocked = try await client.execute(uri: path + "/content", method: .get, headers: headers)
      #expect(blocked.status == .conflict)
      let undo = try await client.execute(uri: path + "/restore", method: .post, headers: headers)
      #expect(undo.status == .noContent)
    }
    let now = Date(timeIntervalSince1970: 100)
    let expires = try await repo.scheduleDeletion(first, grace: 10, now: now)
    await #expect(throws: APIError.conflict) { try await repo.restore(first, now: expires) }
    try await repo.expireAssets(now: expires)
    let location = try await repo.inspect(first).handle.blob.location
    #expect(try await repo.redundantVersions(storage: location.storage).isEmpty)
    #expect(try await repo.inspect(first).fingerprint == reference)
    _ = try await other.scheduleDeletion(second, grace: 10, now: now)
    try await repo.expireAssets(now: expires)
    #expect(try await repo.redundantVersions(storage: location.storage) == [location])
    try await repo.finishCleanup(location)
    let replacement = try await repo.register(registration())
    #expect(try await repo.asset(first).replacement == replacement.rawValue)
    #expect(try await other.asset(second).replacement == nil)
  }
}
