import Foundation

/// Evidence belongs to a run. The handle pins the exact bytes, size and storage revision.
struct WorkflowFile: Equatable, Sendable {
  let handle: ArtifactHandle
  let fingerprint: FingerprintReference?
}

struct WorkflowHandoff: Equatable, Sendable {
  let source: WorkflowDefinition.Endpoint
  let destination: WorkflowDefinition.Endpoint
  let file: WorkflowFile
}

struct WorkflowRun: Sendable {
  struct Step: Sendable {
    let inputs: [String: WorkflowHandoff]
    let outputs: [String: WorkflowFile]
  }

  let id: UUID
  let workflowID: String
  let inputs: [String: WorkflowFile]
  let steps: [String: Step]
  let outputs: [String: WorkflowHandoff]
}

enum WorkflowError: Error, Equatable {
  case inputNames
  case outputNames(step: String)
  case missingDependency
  case invalidArtifact(WorkflowDefinition.Endpoint)
  case invalidFingerprint(WorkflowDefinition.Endpoint)
  case fingerprintFailed(FingerprintJobID, FingerprintJobStatus)
}

/// One validated workflow. Each invocation owns its own handoffs and step results.
struct WorkflowOrchestrator: Sendable {
  private typealias Endpoint = WorkflowDefinition.Endpoint
  private let workflow: WorkflowDefinition
  private let artifacts: any WorkflowArtifacts
  private let uploads: any WorkflowUploads
  private let executor: any WorkflowStepExecutor

  init(
    path: String, artifacts: any WorkflowArtifacts, uploads: any WorkflowUploads,
    executor: any WorkflowStepExecutor
  ) async throws {
    workflow = try await WorkflowDefinition.load(path: path)
    self.artifacts = artifacts
    self.uploads = uploads
    self.executor = executor
  }

  func run(inputs: [String: ArtifactID]) async throws -> WorkflowRun {
    guard Set(inputs.keys) == Set(workflow.inputs.keys) else { throw WorkflowError.inputNames }
    let runID = UUID()
    let outgoing = Dictionary(grouping: workflow.edges, by: \.source)
    var handoffs: [String: [String: WorkflowHandoff]] = [:]
    var initial: [String: WorkflowFile] = [:]
    var completed: [String: WorkflowRun.Step] = [:]
    var ready = workflow.steps.keys.filter { workflow.steps[$0]?.inputs.isEmpty == true }

    func assign(_ files: [String: WorkflowFile], from node: String) {
      for (port, file) in files {
        let source = Endpoint(node: node, port: port)
        for edge in outgoing[source] ?? [] {
          let target = edge.destination.node
          handoffs[target, default: [:]][edge.destination.port] =
            WorkflowHandoff(source: source, destination: edge.destination, file: file)
          if let step = workflow.steps[target], handoffs[target]?.count == step.inputs.count {
            ready.append(target)
          }
        }
      }
    }

    for (name, port) in workflow.inputs {
      guard let id = inputs[name] else { throw WorkflowError.inputNames }
      initial[name] = try await evidence(
        id, profile: port.profile, at: Endpoint(node: "workflow", port: name))
    }
    assign(initial, from: "workflow")

    while let name = ready.popLast() {
      try Task.checkCancellation()
      guard let step = workflow.steps[name] else { throw WorkflowError.missingDependency }
      let incoming = handoffs[name, default: [:]]
      let produced = try await execute(runID: runID, name: name, step: step, inputs: incoming)
      let outputs = try await publish(produced, runID: runID, step: name, ports: step.outputs)
      try Task.checkCancellation()
      // Publish the whole step together, including fan-out, only after every output succeeds.
      completed[name] = WorkflowRun.Step(inputs: incoming, outputs: outputs)
      assign(outputs, from: name)
    }
    guard completed.count == workflow.steps.count else { throw WorkflowError.missingDependency }
    return WorkflowRun(
      id: runID, workflowID: workflow.header.id, inputs: initial, steps: completed,
      outputs: handoffs["workflow", default: [:]])
  }

  private func execute(
    runID: UUID, name: String, step: WorkflowDefinition.Step, inputs: [String: WorkflowHandoff]
  ) async throws -> [String: ArtifactUpload] {
    guard let microVM = workflow.microVMs[step.microVM] else {
      throw WorkflowDefinition.ValidationError.unknownMicroVM(step: name, name: step.microVM)
    }
    var staged: [String: StagedArtifact] = [:]
    defer {
      for file in staged.values { try? file.discard() }
    }
    for (port, handoff) in inputs {
      staged[port] = try await artifacts.fetch(handoff.file.handle.id)
    }
    try Task.checkCancellation()
    return try await executor.execute(
      runID: runID, step: name, microVM: microVM, inputs: staged.mapValues(\.fileURL))
  }

  private func publish(
    _ files: [String: ArtifactUpload], runID: UUID, step: String,
    ports: [String: WorkflowDefinition.Port]
  ) async throws -> [String: WorkflowFile] {
    guard Set(files.keys) == Set(ports.keys) else { throw WorkflowError.outputNames(step: step) }
    var outputs: [String: WorkflowFile] = [:]
    for (name, upload) in files {
      guard let port = ports[name] else { throw WorkflowError.outputNames(step: step) }
      try Task.checkCancellation()
      let endpoint = Endpoint(node: step, port: name)
      let grant = try await uploads.begin(upload)
      let id = ArtifactID(grant.uploadID)
      switch grant {
      case .reused: break
      case .single, .multipart:
        try await executor.transfer(grant, runID: runID, for: endpoint)
        guard try await uploads.complete(id) == id else {
          throw WorkflowError.invalidArtifact(endpoint)
        }
      }
      let file = try await evidence(id, profile: port.outputProfile, at: endpoint, expected: upload)
      outputs[name] = file
    }
    return outputs
  }

  private func evidence(
    _ id: ArtifactID, profile: FingerprintProfile?, at endpoint: Endpoint,
    expected: ArtifactUpload? = nil
  ) async throws -> WorkflowFile {
    let record = try await artifacts.inspect(id)
    let blob = record.handle.blob
    guard record.id == id, !record.integrity.isInvalidated, blob.isValid,
      blob.digest.algorithm == "sha256", blob.digest.bytes.count == 32,
      expected.map({ $0.digest == blob.digest && $0.byteCount == blob.byteCount }) != false
    else { throw WorkflowError.invalidArtifact(endpoint) }

    guard let profile else {
      return WorkflowFile(handle: record.handle, fingerprint: nil)
    }
    let reference: FingerprintReference
    if let existing = record.fingerprint {
      reference = existing
    } else {
      reference = try await artifacts.generateReference(for: id, profile: profile)
    }
    guard reference.isValid, reference.profile == profile, reference.artifactDigest == blob.digest
    else { throw WorkflowError.invalidFingerprint(endpoint) }
    return WorkflowFile(handle: record.handle, fingerprint: reference)
  }
}
