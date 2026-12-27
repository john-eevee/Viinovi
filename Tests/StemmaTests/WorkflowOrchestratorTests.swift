import Crypto
import Foundation
import Testing

@testable import Stemma

private actor SequenceExecutor: WorkflowStepExecutor {
  let bucket: FingerprintBucket
  let cleaned: Data
  let corruptTransfer: Bool
  let table = Data("count\n1\n".utf8)
  let summary = Data(#"{"count":1}"#.utf8)
  var calls: [String] = []
  var transfers: [WorkflowDefinition.Endpoint] = []
  var staged: [URL] = []

  init(bucket: FingerprintBucket, cleaned: Data, corruptTransfer: Bool = false) {
    self.bucket = bucket
    self.cleaned = cleaned
    self.corruptTransfer = corruptTransfer
  }

  func execute(
    runID: UUID, step: String, microVM: WorkflowDefinition.MicroVM, inputs: [String: URL]
  ) throws -> [String: ArtifactUpload] {
    calls.append(step)
    staged.append(contentsOf: inputs.values)
    let bytes = try inputs.mapValues { try Data(contentsOf: $0) }
    switch step {
    case "clean":
      #expect(microVM == .image("images/analysis.img"))
      return ["data": upload(cleaned)]
    case "stats":
      #expect(bytes == ["data": cleaned])
      return ["table": upload(table)]
    case "report":
      #expect(microVM == .build("build/reporting.pkl"))
      #expect(bytes == ["data": cleaned, "table": table])
      return ["summary": upload(summary)]
    default: throw TestFailure.unavailable
    }
  }

  private func upload(_ bytes: Data) -> ArtifactUpload {
    ArtifactUpload(
      sha256: Data(SHA256.hash(data: bytes)), byteCount: UInt64(bytes.count), originalName: nil)
  }

  func transfer(
    _ grant: UploadGrant, runID: UUID, for output: WorkflowDefinition.Endpoint
  ) async throws {
    guard case .single(let signed) = grant else { throw TestFailure.unavailable }
    transfers.append(output)
    let key = String(signed.url.path.dropFirst("/research/".count))
    switch output.node {
    case "clean": await bucket.replace(key, with: corruptTransfer ? Data() : cleaned)
    case "stats": await bucket.replace(key, with: table)
    case "report": await bucket.replace(key, with: summary)
    default: throw TestFailure.unavailable
    }
  }
}

@Suite("Workflow orchestration")
struct WorkflowOrchestratorTests {
  private let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

  private func run(
    executor: SequenceExecutor, bucket: FingerprintBucket
  ) async throws -> WorkflowRun {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = try s3TestEnvironment(in: directory)
    let config = try #require(try await ServerConfiguration.load(environment: settings).storage)
    let repository = try SQLiteArtifactRepository(path: config.catalogPath)
    let storage = try S3ArtifactStorage(
      configuration: config, environment: settings, execute: bucket.execute)
    let uploads = ArtifactUploads(storage: storage, repository: repository)
    let dispatcher = LocalFingerprintDispatcher(repository: repository, storage: storage)
    let catalog = ArtifactCatalog(repository: repository, storage: storage, dispatcher: dispatcher)
    let orchestrator = try await WorkflowOrchestrator(
      path: root.appendingPathComponent("examples/workflow.pkl").path,
      artifacts: catalog, uploads: uploads, executor: executor)
    let bytes = Data(">raw\nACGT\n".utf8)
    let request = ArtifactUpload(
      sha256: Data(SHA256.hash(data: bytes)), byteCount: UInt64(bytes.count), originalName: nil)
    let raw = ArtifactID(try await uploads.begin(request).uploadID)
    await bucket.replace(storage.objectKey(raw), with: bytes)
    _ = try await uploads.complete(raw)
    return try await withThrowingTaskGroup(of: WorkflowRun.self) { group in
      group.addTask {
        try await dispatcher.run()
        throw TestFailure.unavailable
      }
      group.addTask { try await orchestrator.run(inputs: ["raw": raw]) }
      group.addTask {
        try await Task.sleep(for: .seconds(10))
        throw TestFailure.unavailable
      }
      defer { group.cancelAll() }
      return try #require(try await group.next())
    }
  }

  @Test func publishesOneFingerprintForBothConsumers() async throws {
    let bucket = FingerprintBucket(objects: [:])
    let executor = SequenceExecutor(bucket: bucket, cleaned: Data(">clean\nACGT\n".utf8))
    let result = try await run(executor: executor, bucket: bucket)
    let file = try #require(result.steps["clean"]?.outputs["data"])
    let reference = try #require(file.fingerprint)
    #expect(reference.artifactDigest == file.handle.blob.digest)
    #expect(reference.profile.algorithm == "order-independent")
    #expect(result.steps["stats"]?.inputs["data"]?.file == file)
    #expect(result.steps["report"]?.inputs["data"]?.file == file)
    #expect(result.steps["stats"]?.inputs["data"]?.source == .init(node: "clean", port: "data"))
    #expect(result.steps["report"]?.inputs["table"]?.file.fingerprint?.profile.format == "csv")
    #expect(result.outputs["summary"]?.file.fingerprint?.profile.format == "json")
    #expect(await executor.calls == ["clean", "stats", "report"])
    #expect(await executor.transfers.count == 3)
    #expect(await bucket.writes == 4)
    for url in await executor.staged {
      #expect(!FileManager.default.fileExists(atPath: url.path))
    }
  }

  @Test func reusedBytesStillGetTheirOwnReference() async throws {
    let bucket = FingerprintBucket(objects: [:])
    let executor = SequenceExecutor(bucket: bucket, cleaned: Data(">raw\nACGT\n".utf8))
    let result = try await run(executor: executor, bucket: bucket)
    let raw = try #require(result.inputs["raw"])
    let clean = try #require(result.steps["clean"]?.outputs["data"])
    #expect(raw.handle.blob == clean.handle.blob)
    #expect(raw.handle.id != clean.handle.id)
    #expect(raw.fingerprint != clean.fingerprint)
    #expect(await executor.transfers.count == 2)
  }

  @Test func fingerprintFailureStopsBeforeHandoff() async throws {
    let bucket = FingerprintBucket(objects: [:])
    let executor = SequenceExecutor(bucket: bucket, cleaned: Data("invalid FASTA".utf8))
    do {
      _ = try await run(executor: executor, bucket: bucket)
      Issue.record("Expected fingerprint generation to fail")
    } catch WorkflowError.fingerprintFailed(_, .failed) {
      #expect(await executor.calls == ["clean"])
      #expect(await executor.transfers.count == 1)
      #expect(await bucket.writes == 1)
    }
  }

  @Test func uploadMismatchStopsBeforeFingerprintAndHandoff() async throws {
    let bucket = FingerprintBucket(objects: [:])
    let executor = SequenceExecutor(
      bucket: bucket, cleaned: Data(">clean\nACGT\n".utf8), corruptTransfer: true)
    await #expect(throws: S3Error.uploadMismatch) {
      try await run(executor: executor, bucket: bucket)
    }
    #expect(await executor.calls == ["clean"])
    #expect(await bucket.writes == 1)
  }
}
