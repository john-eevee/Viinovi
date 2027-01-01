import AsyncHTTPClient
import Crypto
import Foundation
import Testing

@testable import ViinoviAdapters
@testable import ViinoviCore
@testable import ViinoviServer

struct PreparedImage: VMImageResolver {
  let image: BootImage

  func resolve(_ source: WorkflowDefinition.MicroVM) -> BootImage { image }
}

private actor TestLauncher: VirtioFSLauncher {
  enum Failure {
    case guest, missing, directory, badFingerprint, badUpload, secondFingerprint
  }

  let failure: Failure
  private(set) var calls: [String] = []

  init(_ failure: Failure) { self.failure = failure }

  func run(_ request: VMRequest) throws {
    calls.append(request.step)
    let input = try Data(contentsOf: request.input.appendingPathComponent("raw/a.fa"))
    #expect(input == Data(">raw\nACGT\n".utf8))
    let reads = request.output.appendingPathComponent("reads")
    try FileManager.default.createDirectory(at: reads, withIntermediateDirectories: false)
    let output = reads.appendingPathComponent("clean.fa")
    switch failure {
    case .guest: throw VirtioFSError.guestFailed(1)
    case .missing: return
    case .directory:
      try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    case .badFingerprint: try Data("invalid FASTA".utf8).write(to: output)
    case .badUpload: try Data(">clean\nACGT\n".utf8).write(to: output)
    case .secondFingerprint:
      try Data(">clean\nACGT\n".utf8).write(to: output)
      try Data("invalid FASTA".utf8).write(to: reads.appendingPathComponent("second.fa"))
    }
  }
}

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
    _ invocation: StepInvocation, inputs: PortFiles<WorkflowInput>,
    outputs: [String: OutputSelector]
  ) throws -> PortFiles<ArtifactUpload> {
    calls.append(invocation.step)
    staged.append(contentsOf: inputs.values.flatMap(\.values).map(\.url))
    let bytes = try inputs.mapValues { try Data(contentsOf: #require($0.values.first).url) }
    switch invocation.step {
    case "clean":
      #expect(invocation.microVM == .image("images/analysis.img"))
      return ["data": ["clean.fa": upload(cleaned)]]
    case "stats":
      #expect(bytes == ["data": cleaned])
      return ["table": ["table": upload(table)]]
    case "report":
      #expect(invocation.microVM == .build("build/reporting.pkl"))
      #expect(bytes == ["data": cleaned, "table": table])
      return ["summary": ["summary.json": upload(summary)]]
    default: throw TestFailure.unavailable
    }
  }

  func release(runID: UUID, step: String) {}

  private func upload(_ bytes: Data) -> ArtifactUpload {
    ArtifactUpload(
      sha256: Data(SHA256.hash(data: bytes)), byteCount: UInt64(bytes.count), originalName: nil)
  }

  func transfer(
    _ grant: UploadGrant, runID: UUID, for output: WorkflowDefinition.Endpoint, filename: String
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
    bucket: FingerprintBucket, timeout: Duration = .seconds(10), rejectPut: Bool = false,
    workflow: String = "Examples/workflow.pkl",
    inputs: PortFiles<Data> = ["raw": ["a.fa": Data(">raw\nACGT\n".utf8)]],
    executor: (ArtifactUploads, URL) -> any WorkflowStepExecutor
  ) async throws -> WorkflowRun {
    let directory = root.appendingPathComponent(".build").appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = try s3TestEnvironment(in: directory)
    let config = try #require(try await ServerConfiguration.load(environment: settings).storage)
    let repository = try SQLiteArtifactRepository(path: config.catalogPath)
    let storage = try S3ArtifactStorage(
      configuration: config, environment: settings,
      execute: testBucket(bucket, rejectPut: rejectPut))
    let uploads = ArtifactUploads(storage: storage, repository: repository)
    let dispatcher = LocalFingerprintDispatcher(repository: repository, storage: storage)
    let catalog = ArtifactCatalog(repository: repository, storage: storage, dispatcher: dispatcher)
    let workspaces = directory.appendingPathComponent("workspaces")
    try FileManager.default.createDirectory(at: workspaces, withIntermediateDirectories: false)
    defer {
      #expect((try? FileManager.default.contentsOfDirectory(atPath: workspaces.path)) == [])
    }
    let orchestrator = try await WorkflowOrchestrator(
      path: root.appendingPathComponent(workflow).path,
      artifacts: catalog, uploads: uploads, executor: executor(uploads, workspaces))
    let bindings = try await register(inputs, uploads: uploads, storage: storage, bucket: bucket)
    return try await withThrowingTaskGroup(of: WorkflowRun.self) { group in
      group.addTask {
        try await dispatcher.run()
        throw TestFailure.unavailable
      }
      group.addTask { try await orchestrator.run(inputs: bindings) }
      group.addTask {
        try await Task.sleep(for: timeout)
        throw TestFailure.unavailable
      }
      defer { group.cancelAll() }
      return try #require(try await group.next())
    }
  }

  private func register(
    _ inputs: PortFiles<Data>, uploads: ArtifactUploads, storage: S3ArtifactStorage,
    bucket: FingerprintBucket
  ) async throws -> PortFiles<ArtifactID> {
    var result: PortFiles<ArtifactID> = [:]
    for (port, files) in inputs {
      result[port] = [:]
      for (name, bytes) in files {
        let request = ArtifactUpload(
          sha256: Data(SHA256.hash(data: bytes)), byteCount: UInt64(bytes.count),
          originalName: name)
        let id = ArtifactID(try await uploads.begin(request).uploadID)
        await bucket.replace(storage.objectKey(id), with: bytes)
        result[port]?[name] = try await uploads.complete(id)
      }
    }
    return result
  }

  private func testBucket(
    _ bucket: FingerprintBucket, rejectPut: Bool
  ) -> S3ArtifactStorage.Execute {
    { request in
      let url = URL(string: request.url)
      if request.method == .PUT, let url, url.path.hasPrefix("/research/artifacts/") {
        if rejectPut { return HTTPClientResponse(status: .serviceUnavailable) }
        var bytes = Data()
        for try await chunk in try #require(request.body) {
          bytes.append(contentsOf: chunk.readableBytesView)
        }
        #expect(
          request.headers.first(name: "x-amz-checksum-sha256")
            == Data(SHA256.hash(data: bytes)).base64EncodedString())
        await bucket.replace(String(url.path.dropFirst("/research/".count)), with: bytes)
        return HTTPClientResponse(status: .ok)
      }
      return try await bucket.execute(request)
    }
  }

  @Test func publishesOneFingerprintForBothConsumers() async throws {
    let bucket = FingerprintBucket(objects: [:])
    let executor = SequenceExecutor(bucket: bucket, cleaned: Data(">clean\nACGT\n".utf8))
    let result = try await run(bucket: bucket) { _, _ in executor }
    let files = try #require(result.steps["clean"]?.outputs["data"])
    let file = try #require(files["clean.fa"])
    let reference = try #require(file.fingerprint)
    #expect(reference.artifactDigest == file.handle.blob.digest)
    #expect(reference.profile.algorithm == "order-independent")
    #expect(result.steps["stats"]?.inputs["data"]?.files == files)
    #expect(result.steps["report"]?.inputs["data"]?.files == files)
    #expect(result.steps["stats"]?.inputs["data"]?.source == .init(node: "clean", port: "data"))
    let table = result.steps["report"]?.inputs["table"]?.files["table"]
    #expect(table?.fingerprint?.profile.format == "csv")
    #expect(result.outputs["summary"]?.files["summary.json"]?.fingerprint?.profile.format == "json")
    #expect(await executor.calls == ["clean", "stats", "report"])
    #expect(await executor.transfers.count == 3)
    #expect(await bucket.writes == 4)
    for url in await executor.staged {
      #expect(!FileManager.default.fileExists(atPath: url.path))
    }
  }

  @Test func rejectsEmptyAndMismatchedInputBindings() async throws {
    let bucket = FingerprintBucket(objects: [:])
    let executor = SequenceExecutor(bucket: bucket, cleaned: Data(">clean\nACGT\n".utf8))
    let endpoint = WorkflowDefinition.Endpoint(node: "workflow", port: "raw")
    for inputs in [[:], ["wrong.csv": Data("a,b\n".utf8)]] {
      await #expect(throws: WorkflowError.invalidFiles(endpoint)) {
        try await run(bucket: bucket, inputs: ["raw": inputs]) { _, _ in executor }
      }
    }
    #expect(await executor.calls.isEmpty)
    #expect(await bucket.writes == 0)
  }

  @Test func reusedBytesStillGetTheirOwnReference() async throws {
    let bucket = FingerprintBucket(objects: [:])
    let executor = SequenceExecutor(bucket: bucket, cleaned: Data(">raw\nACGT\n".utf8))
    let result = try await run(bucket: bucket) { _, _ in executor }
    let raw = try #require(result.inputs["raw"]?["a.fa"])
    let clean = try #require(result.steps["clean"]?.outputs["data"]?["clean.fa"])
    #expect(raw.handle.blob == clean.handle.blob)
    #expect(raw.handle.id != clean.handle.id)
    #expect(raw.fingerprint != clean.fingerprint)
    #expect(await executor.transfers.count == 2)
  }

  @Test func fingerprintFailureStopsBeforeHandoff() async throws {
    let bucket = FingerprintBucket(objects: [:])
    let executor = SequenceExecutor(bucket: bucket, cleaned: Data("invalid FASTA".utf8))
    do {
      _ = try await run(bucket: bucket) { _, _ in executor }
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
      try await run(bucket: bucket) { _, _ in executor }
    }
    #expect(await executor.calls == ["clean"])
    #expect(await bucket.writes == 1)
  }

  @Test(arguments: [
    TestLauncher.Failure.guest, .missing, .directory, .badFingerprint, .badUpload,
    .secondFingerprint,
  ])
  private func vmFailureStopsTheRun(_ failure: TestLauncher.Failure) async throws {
    let bucket = FingerprintBucket(objects: [:])
    let launcher = TestLauncher(failure)
    let image = PreparedImage(image: .rawDisk(root.appendingPathComponent("image")))
    do {
      _ = try await run(bucket: bucket, rejectPut: failure == .badUpload) { uploads, directory in
        VirtioFSExecutor(root: directory, resolver: image, launcher: launcher, transfer: uploads)
      }
      Issue.record("Expected the run to stop")
    } catch VirtioFSError.guestFailed(1) {
      #expect(failure == .guest)
    } catch VirtioFSError.matchCount("data", 0) {
      #expect(failure == .missing)
    } catch VirtioFSError.unsafeOutput("data") {
      #expect(failure == .directory)
    } catch WorkflowError.fingerprintFailed(_, .failed) {
      #expect(failure == .badFingerprint || failure == .secondFingerprint)
    } catch S3Error.uploadMismatch {
      #expect(failure == .badUpload)
    }
    #expect(await launcher.calls == ["clean"])
    #expect(await bucket.writes == (failure == .secondFingerprint ? 2 : 1))
    let artifacts = await bucket.objects.keys.filter { $0.hasPrefix("artifacts/") }
    let expected = failure == .badFingerprint ? 2 : 1
    #expect(artifacts.count == (failure == .secondFingerprint ? 3 : expected))
  }

  #if os(Linux) && arch(x86_64)
    func runGuest(
      workflow: String, archive: String, inputs: PortFiles<Data>, bucket: FingerprintBucket
    ) async throws -> WorkflowRun {
      let environment = ProcessInfo.processInfo.environment
      let kernel = try #require(environment["VIINOVI_VM_KERNEL"])
      let daemon = try #require(environment["VIINOVI_VIRTIOFSD"])
      let image = PreparedImage(
        image: .initramfs(
          kernel: URL(fileURLWithPath: kernel),
          archive: root.appendingPathComponent(".build/\(archive)")))
      let launcher = QEMUVirtioFSLauncher(
        qemu: URL(fileURLWithPath: "/usr/bin/qemu-system-x86_64"),
        virtiofsd: URL(fileURLWithPath: daemon), timeout: .seconds(30))
      return try await run(
        bucket: bucket, timeout: .seconds(100), workflow: workflow, inputs: inputs
      ) {
        VirtioFSExecutor(root: $1, resolver: image, launcher: launcher, transfer: $0)
      }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VIINOVI_VIRTIOFS_SMOKE"] == "1"))
    func virtioFSSmoke() async throws {
      let bucket = FingerprintBucket(objects: [:])
      let inputs = ["a.fa": Data(">raw\nACGT\n".utf8), "b.fa": Data(">second\nTT\n".utf8)]
      let result = try await runGuest(
        workflow: "Examples/workflow.pkl", archive: "virtiofs-smoke.cpio.gz",
        inputs: ["raw": inputs], bucket: bucket)
      let cleaned = try #require(result.steps["clean"]?.outputs["data"])
      #expect(Set(cleaned.keys) == ["a.fa", "b.fa"])
      #expect(cleaned.mapValues(\.handle.blob) == result.inputs["raw"]?.mapValues(\.handle.blob))
      #expect(cleaned["a.fa"]?.handle.id != cleaned["b.fa"]?.handle.id)
      #expect(cleaned.values.allSatisfy { $0.fingerprint != nil })
      #expect(result.steps["stats"]?.inputs["data"]?.files == cleaned)
      #expect(result.steps["report"]?.inputs["data"]?.files == cleaned)
      let summary = try #require(result.outputs["summary"]?.files["summary-42.json"])
      #expect(await bucket.objects[summary.handle.blob.location.key] == Data(#"{"count":2}"#.utf8))
      #expect(summary.fingerprint != nil)
    }

  #endif
}
