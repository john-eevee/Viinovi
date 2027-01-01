import Crypto
import Foundation
import PropertyBased
import Testing

@testable import ViinoviAdapters
@testable import ViinoviCore

private typealias Edge = WorkflowDefinition.Edge
private typealias Endpoint = WorkflowDefinition.Endpoint

/// All outputs share bytes but have distinct registrations and references.
private actor GraphServices: WorkflowStepExecutor, WorkflowUploads, WorkflowArtifacts {
  private let bytes = Data("{}".utf8)
  private var records: [ArtifactID: ArtifactRecord] = [:]
  enum Failure {
    case upload, fingerprint
  }

  private let failSecond: Failure?
  private(set) var calls: [String] = []
  private(set) var fingerprints = 0

  init(failSecond: Failure? = nil) {
    self.failSecond = failSecond
  }

  func execute(
    _ invocation: StepInvocation, inputs: PortFiles<WorkflowInput>,
    outputs: [String: OutputSelector]
  ) throws -> PortFiles<ArtifactUpload> {
    calls.append(invocation.step)
    #expect(invocation.program == .command(["true"]))
    for input in inputs.values.flatMap(\.values) {
      #expect(try Data(contentsOf: input.url) == bytes)
    }
    let upload = ArtifactUpload(
      sha256: Data(SHA256.hash(data: bytes)), byteCount: UInt64(bytes.count), originalName: nil)
    return ["left": ["a.json": upload, "b.json": upload], "right": ["right": upload]]
  }

  func release(runID: UUID, step: String) {}

  func begin(_ upload: ArtifactUpload) throws -> UploadGrant {
    if failSecond == .upload && records.count == 1 { throw TestFailure.unavailable }
    let id = ArtifactID()
    let blob = ArtifactBlob(
      location: artifactLocation, digest: upload.digest, byteCount: upload.byteCount)
    let registration = ArtifactRegistration(
      blob: blob, originalName: nil, storageChecksum: nil, fingerprint: nil)
    records[id] = ArtifactRecord(id: id, registration: registration, registeredAt: Date())
    return .reused(.init(artifactID: id.rawValue, reused: true))
  }

  func complete(_ id: ArtifactID) throws -> ArtifactID { throw TestFailure.unavailable }

  func transfer(
    _ grant: UploadGrant, runID: UUID, for output: Endpoint, filename: String
  ) throws {
    throw TestFailure.unavailable
  }

  func inspect(_ id: ArtifactID) throws -> ArtifactRecord {
    try #require(records[id])
  }

  func generateReference(
    for id: ArtifactID, profile: FingerprintProfile
  ) throws -> FingerprintReference {
    if failSecond == .fingerprint && fingerprints == 1 { throw TestFailure.unavailable }
    var record = try inspect(id)
    let location = ArtifactLocation(
      storage: "test", key: id.rawValue.uuidString, revision: .immutableKey)
    let file = ArtifactBlob(location: location, digest: reference.blob.digest, byteCount: 2)
    let generated = FingerprintReference(
      artifactDigest: record.handle.blob.digest, blob: file, profile: profile)
    record.fingerprint = generated
    records[id] = record
    fingerprints += 1
    return generated
  }

  func fetch(_ id: ArtifactID) throws -> StagedArtifact {
    let record = try inspect(id)
    #expect(record.fingerprint != nil)
    let directory = try s3TestDirectory()
    let file = directory.appendingPathComponent("input")
    try bytes.write(to: file)
    return StagedArtifact(fileURL: file, directory: directory)
  }
}

@Suite("Workflow properties")
struct WorkflowPropertyTests {
  private let schema = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Config/workflow/Workflow.pkl")
  private let choices = Gen.int(in: 0...100).array(of: 1...10)

  // Each step selects two earlier outputs. The first step is the only root.
  private func connections(_ choices: [Int]) -> [Edge] {
    var edges: [Edge] = []
    for (index, choice) in choices.enumerated() {
      let target = "s\(index + 1)"
      let left = choice % (index + 1)
      let right = (choice / 2) % (index + 1)
      edges.append(
        Edge(
          source: Endpoint(node: "s\(left)", port: "left"),
          destination: Endpoint(node: target, port: "first")))
      edges.append(
        Edge(
          source: Endpoint(node: "s\(right)", port: "right"),
          destination: Endpoint(node: target, port: "second")))
    }
    return edges
  }

  private func orchestrator(
    edges: [Edge], services: GraphServices
  ) async throws -> WorkflowOrchestrator {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("graph.pkl")
    let nodes = Set(edges.flatMap { [$0.source.node, $0.destination.node] })
    let steps = nodes.sorted().map { name in
      let ports = Set(edges.filter { $0.destination.node == name }.map(\.destination.port))
      let inputs = ports.sorted().map {
        "[\"\($0)\"] = file"
      }.joined(separator: "; ")
      return """
        ["\(name)"] {
          microVM = "vm"
          entrypoint { command = List("true") }
          inputs { \(inputs) }
          outputs { ["left"] = (file) { glob = "*.json" }; ["right"] = file }
        }
        """
    }
    let links = edges.map { edge in
      """
      new {
        from { node = "\(edge.source.node)"; port = "\(edge.source.port)" }
        to { node = "\(edge.destination.node)"; port = "\(edge.destination.port)" }
      }
      """
    }
    let module = """
      amends "\(schema.absoluteString)"
      workflow { id = "graph"; name = "Graph" }
      local file = new Port { format = "json" }
      microVMs { ["vm"] { image = "vm.img" } }
      steps {
      \(steps.joined(separator: "\n"))
      }
      edges {
      \(links.joined(separator: "\n"))
      }
      """
    try module.write(to: path, atomically: true, encoding: .utf8)
    return try await WorkflowOrchestrator(
      path: path.path, artifacts: services, uploads: services, executor: services)
  }

  @Test func handoffsPreserveIdentityInAnyEdgeOrder() async {
    await propertyCheck(count: 30, input: choices, Gen.shuffled(0..<20)) { choices, indices in
      let edges = connections(choices)
      let shuffled = indices.filter { $0 < edges.count }.map { edges[$0] }
      for order in [edges, shuffled] {
        let services = GraphServices()
        let graph = try await orchestrator(edges: order, services: services)
        let result = try await graph.run(inputs: [:])
        let calls = await services.calls
        #expect(calls.count == choices.count + 1)
        #expect(Set(calls).count == calls.count)
        #expect(await services.fingerprints == 3 * calls.count)
        let outputs = result.steps.values.flatMap { $0.outputs.values }.flatMap(\.values)
        #expect(Set(outputs.map(\.handle.id)).count == 3 * calls.count)
        #expect(Set(outputs.map(\.handle.blob.digest)).count == 1)
        #expect(Set(outputs.compactMap(\.fingerprint)).count == 3 * calls.count)
        for edge in edges {
          let producer = try #require(calls.firstIndex(of: edge.source.node))
          let consumer = try #require(calls.firstIndex(of: edge.destination.node))
          #expect(producer < consumer)
          let file = try #require(result.steps[edge.source.node]?.outputs[edge.source.port])
          let handoff = try #require(
            result.steps[edge.destination.node]?.inputs[edge.destination.port])
          #expect(
            handoff
              == WorkflowHandoff(
                source: edge.source, destination: edge.destination, files: file))
        }
      }
    }
  }

  @Test(arguments: [GraphServices.Failure.upload, .fingerprint])
  private func secondOutputFailureBlocksEveryConsumer(_ failure: GraphServices.Failure) async {
    await propertyCheck(count: 20, input: choices) { choices in
      let services = GraphServices(failSecond: failure)
      let graph = try await orchestrator(edges: connections(choices), services: services)
      await #expect(throws: TestFailure.unavailable) { try await graph.run(inputs: [:]) }
      #expect(await services.calls == ["s0"])
      #expect(await services.fingerprints == 1)
    }
  }

  @Test func cycleFailsBeforeExecution() async {
    await propertyCheck(count: 20, input: choices) { choices in
      let services = GraphServices()
      let back = Edge(
        source: Endpoint(node: "s\(choices.count)", port: "left"),
        destination: Endpoint(node: "s0", port: "back"))
      do {
        _ = try await orchestrator(edges: connections(choices) + [back], services: services)
        Issue.record("Expected a cycle")
      } catch WorkflowDefinition.ValidationError.cycle(let path) {
        #expect(path.first == path.last)
        #expect(path.contains("s0"))
      }
      #expect(await services.calls.isEmpty)
    }
  }

  @Test func competingSourceFailsBeforeExecution() async {
    await propertyCheck(count: 20, input: choices) { choices in
      let services = GraphServices()
      let edges = connections(choices)
      let target = try #require(edges.last?.destination)
      let competing = Edge(source: Endpoint(node: "s0", port: "left"), destination: target)
      await #expect(throws: WorkflowDefinition.ValidationError.competingSources(target)) {
        try await orchestrator(edges: edges + [competing], services: services)
      }
      #expect(await services.calls.isEmpty)
    }
  }
}
