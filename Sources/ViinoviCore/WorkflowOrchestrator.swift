import Foundation

/// Evidence belongs to a run. The handle pins the exact bytes, size and storage revision.
package struct WorkflowFile: Codable, Equatable, Sendable {
  package let handle: ArtifactHandle
  package let fingerprint: FingerprintReference?
}

package struct WorkflowHandoff: Codable, Equatable, Sendable {
  package let source: WorkflowDefinition.Endpoint
  package let destination: WorkflowDefinition.Endpoint
  package let files: [String: WorkflowFile]

  package init(
    source: WorkflowDefinition.Endpoint, destination: WorkflowDefinition.Endpoint,
    files: [String: WorkflowFile]
  ) {
    self.source = source
    self.destination = destination
    self.files = files
  }
}

package struct WorkflowRun: Sendable {
  package struct Step: Codable, Sendable {
    package let inputs: [String: WorkflowHandoff]
    package let outputs: PortFiles<WorkflowFile>
  }

  package let id: UUID
  package let workflowID: String
  package let inputs: PortFiles<WorkflowFile>
  package let steps: [String: Step]
  package let outputs: [String: WorkflowHandoff]
}

package enum WorkflowError: Error, Equatable {
  case inputNames
  case invalidFiles(WorkflowDefinition.Endpoint)
  case outputNames(step: String)
  case missingDependency
  case invalidArtifact(WorkflowDefinition.Endpoint)
  case invalidFingerprint(WorkflowDefinition.Endpoint)
  case fingerprintFailed(FingerprintJobID, FingerprintJobStatus)
}

/// One validated workflow. Each invocation owns its own handoffs and step results.
package struct WorkflowOrchestrator: Sendable {
  typealias Endpoint = WorkflowDefinition.Endpoint
  let workflow: WorkflowDefinition
  private let programs: [String: GuestProgram]
  private let artifacts: any WorkflowArtifacts
  private let uploads: any WorkflowUploads
  private let executor: any WorkflowStepExecutor

  package init(
    workflow: WorkflowDefinition, programs: [String: GuestProgram],
    artifacts: any WorkflowArtifacts,
    uploads: any WorkflowUploads, executor: any WorkflowStepExecutor
  ) {
    self.workflow = workflow
    self.programs = programs
    self.artifacts = artifacts
    self.uploads = uploads
    self.executor = executor
  }

  package func run(inputs: PortFiles<ArtifactID>) async throws -> WorkflowRun {
    let runID = UUID()
    let outgoing = Dictionary(grouping: workflow.edges, by: \.source)
    var handoffs: [String: [String: WorkflowHandoff]] = [:]
    let initial = try await bindInputs(inputs)
    var completed: [String: WorkflowRun.Step] = [:]
    var ready = workflow.steps.keys.filter { workflow.steps[$0]?.inputs.isEmpty == true }

    func assign(_ files: PortFiles<WorkflowFile>, from node: String) {
      for (port, members) in files {
        let source = Endpoint(node: node, port: port)
        for edge in outgoing[source] ?? [] {
          let target = edge.destination.node
          handoffs[target, default: [:]][edge.destination.port] =
            WorkflowHandoff(source: source, destination: edge.destination, files: members)
          if let step = workflow.steps[target], handoffs[target]?.count == step.inputs.count {
            ready.append(target)
          }
        }
      }
    }

    assign(initial, from: "workflow")

    while let name = ready.popLast() {
      try Task.checkCancellation()
      guard workflow.steps[name] != nil else { throw WorkflowError.missingDependency }
      let incoming = handoffs[name, default: [:]]
      let result = try await runStep(runID: runID, name: name, inputs: incoming)
      // Publish the whole step together, including fan-out, only after every output succeeds.
      completed[name] = result
      assign(result.outputs, from: name)
    }
    guard completed.count == workflow.steps.count else { throw WorkflowError.missingDependency }
    for (name, port) in workflow.outputs {
      let endpoint = Endpoint(node: "workflow", port: name)
      guard let members = handoffs["workflow"]?[name]?.files else {
        throw WorkflowError.missingDependency
      }
      try validateNames(members.keys, port: port, at: endpoint)
    }
    return WorkflowRun(
      id: runID, workflowID: workflow.workflow.id, inputs: initial, steps: completed,
      outputs: handoffs["workflow", default: [:]])
  }

  package func runStep(
    runID: UUID, name: String, inputs: [String: WorkflowHandoff]
  ) async throws -> WorkflowRun.Step {
    guard let step = workflow.steps[name], Set(inputs.keys) == Set(step.inputs.keys) else {
      throw WorkflowError.missingDependency
    }
    let produced = try await execute(runID: runID, name: name, step: step, inputs: inputs)
    let outputs: PortFiles<WorkflowFile>
    do {
      outputs = try await publish(produced, runID: runID, step: name, ports: step.outputs)
    } catch {
      try await executor.release(runID: runID, step: name)
      throw error
    }
    try await executor.release(runID: runID, step: name)
    try Task.checkCancellation()
    return WorkflowRun.Step(inputs: inputs, outputs: outputs)
  }

  package func bindInputs(
    _ inputs: PortFiles<ArtifactID>, ports: Set<String>? = nil
  ) async throws -> PortFiles<WorkflowFile> {
    guard Set(inputs.keys) == (ports ?? Set(workflow.inputs.keys)) else {
      throw WorkflowError.inputNames
    }
    var initial: PortFiles<WorkflowFile> = [:]
    for (name, port) in workflow.inputs where inputs[name] != nil {
      let endpoint = Endpoint(node: "workflow", port: name)
      guard let members = inputs[name] else { throw WorkflowError.inputNames }
      try validateNames(members.keys, port: port, at: endpoint)
      for (filename, id) in members {
        initial[name, default: [:]][filename] = try await evidence(
          id, profile: port.profile, at: endpoint)
      }
    }
    return initial
  }

  private func execute(
    runID: UUID, name: String, step: WorkflowDefinition.Step, inputs: [String: WorkflowHandoff]
  ) async throws -> PortFiles<ArtifactUpload> {
    guard let microVM = workflow.microVMs[step.microVM] else {
      throw WorkflowDefinition.ValidationError.unknownMicroVM(step: name, name: step.microVM)
    }
    guard let program = programs[name] else {
      throw WorkflowDefinition.ValidationError.invalidEntrypoint(name)
    }
    var staged: [StagedArtifact] = []
    var files: PortFiles<WorkflowInput> = [:]
    var selectors: [String: OutputSelector] = [:]
    defer {
      for file in staged { try? file.discard() }
    }
    for (port, handoff) in inputs {
      guard let declaration = step.inputs[port] else { throw WorkflowError.inputNames }
      let selector = try validateNames(
        handoff.files.keys, port: declaration, at: handoff.destination)
      for (filename, member) in handoff.files {
        let file = try await artifacts.fetch(member.handle.id)
        staged.append(file)
        let path =
          selector?.relativePath(for: filename)
          ?? (handoff.files.count == 1 ? port : "\(port)/\(filename)")
        files[port, default: [:]][filename] = WorkflowInput(
          url: file.fileURL, handle: member.handle, relativePath: path)
      }
    }
    for (port, declaration) in step.outputs {
      guard let selector = OutputSelector(port: port, glob: declaration.glob) else {
        throw WorkflowDefinition.ValidationError.invalidSelector(Endpoint(node: name, port: port))
      }
      selectors[port] = selector
    }
    try Task.checkCancellation()
    let invocation = StepInvocation(runID: runID, step: name, microVM: microVM, program: program)
    return try await executor.execute(invocation, inputs: files, outputs: selectors)
  }

  @discardableResult
  func validateNames(
    _ names: some Collection<String>, port: WorkflowDefinition.Port, at endpoint: Endpoint
  ) throws -> OutputSelector? {
    guard !names.isEmpty, names.allSatisfy(OutputSelector.isSafeName) else {
      throw WorkflowError.invalidFiles(endpoint)
    }
    guard let glob = port.glob else { return nil }
    guard let selector = OutputSelector(port: endpoint.port, glob: glob),
      names.allSatisfy(selector.matches)
    else { throw WorkflowError.invalidFiles(endpoint) }
    return selector
  }

  private func publish(
    _ files: PortFiles<ArtifactUpload>, runID: UUID, step: String,
    ports: [String: WorkflowDefinition.Port]
  ) async throws -> PortFiles<WorkflowFile> {
    guard Set(files.keys) == Set(ports.keys) else { throw WorkflowError.outputNames(step: step) }
    var outputs: PortFiles<WorkflowFile> = [:]
    for (name, port) in ports {
      let endpoint = Endpoint(node: step, port: name)
      guard let members = files[name], port.glob != nil || members.count == 1,
        members.values.allSatisfy(\.isValid)
      else { throw WorkflowError.invalidFiles(endpoint) }
      try validateNames(members.keys, port: port, at: endpoint)
    }
    for (name, members) in files {
      guard let port = ports[name] else { throw WorkflowError.outputNames(step: step) }
      let endpoint = Endpoint(node: step, port: name)
      for filename in members.keys.sorted() {
        guard let upload = members[filename] else { throw WorkflowError.invalidFiles(endpoint) }
        try Task.checkCancellation()
        let grant = try await uploads.begin(upload)
        let id = ArtifactID(grant.uploadID)
        switch grant {
        case .reused: break
        case .single, .multipart:
          try await executor.transfer(grant, runID: runID, for: endpoint, filename: filename)
          guard try await uploads.complete(id) == id else {
            throw WorkflowError.invalidArtifact(endpoint)
          }
        }
        let file = try await evidence(
          id, profile: port.outputProfile, at: endpoint, expected: upload)
        outputs[name, default: [:]][filename] = file
      }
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
