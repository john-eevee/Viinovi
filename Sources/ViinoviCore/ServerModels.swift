import Foundation

package enum APIError: Error {
  case missing, conflict, invalid, unavailable
}

package struct Page: Sendable {
  package let before: Int64
  package let limit: Int

  package init(before: Int64, limit: Int) {
    self.before = before
    self.limit = limit
  }
}

package struct Listing<Item: Encodable & Sendable>: Encodable, Sendable {
  package let items: [Item]
  package let nextCursor: Int64?

  package init(_ rows: [(Int64, Item)], page: Page) {
    items = rows.prefix(page.limit).map { $0.1 }
    nextCursor = rows.count > page.limit ? rows[page.limit - 1].0 : nil
  }
}

package struct Revision: Codable, Sendable {
  package let workflowID: UUID
  package let definition: WorkflowDefinition
  package let programs: [String: GuestProgram]
  package let jobs: [String: UUID]

  package init(definition: WorkflowDefinition, programs: [String: GuestProgram]) {
    workflowID = UUID()
    self.definition = definition
    self.programs = programs
    jobs = definition.steps.mapValues { _ in UUID() }
  }

  package func selection(target: UUID?) throws -> Set<String> {
    guard let target else { return Set(jobs.keys) }
    guard let step = jobs.first(where: { $0.value == target })?.key else { throw APIError.missing }
    let incoming = Dictionary(grouping: definition.edges, by: { $0.destination.node })
    var selected: Set<String> = []
    var pending = [step]
    while let name = pending.popLast() {
      guard selected.insert(name).inserted else { continue }
      for edge in incoming[name] ?? [] where edge.source.node != "workflow" {
        pending.append(edge.source.node)
      }
    }
    return selected
  }

  package func inputPorts(for selected: Set<String>, target: UUID?) -> Set<String> {
    guard target != nil else { return Set(definition.inputs.keys) }
    return Set(
      definition.edges.compactMap { edge in
        edge.source.node == "workflow" && selected.contains(edge.destination.node)
          ? edge.source.port : nil
      })
  }
}

package struct RunResult: Codable, Sendable {
  package let inputs: PortFiles<WorkflowFile>
  package let steps: [String: WorkflowRun.Step]
  package let outputs: PortFiles<WorkflowFile>
  package let handoffs: [String: WorkflowHandoff]

  package init(
    inputs: PortFiles<WorkflowFile>, steps: [String: WorkflowRun.Step],
    outputs: PortFiles<WorkflowFile>, handoffs: [String: WorkflowHandoff]
  ) {
    self.inputs = inputs
    self.steps = steps
    self.outputs = outputs
    self.handoffs = handoffs
  }
}

extension WorkflowOrchestrator {
  package func validateBindings(_ inputs: PortFiles<ArtifactID>, ports: Set<String>) throws {
    guard Set(inputs.keys) == ports else { throw WorkflowError.inputNames }
    for (name, files) in inputs {
      guard let port = workflow.inputs[name] else { throw WorkflowError.inputNames }
      try validateNames(files.keys, port: port, at: Endpoint(node: "workflow", port: name))
    }
  }

  package func finish(
    inputs: PortFiles<WorkflowFile>, steps: [String: WorkflowRun.Step], target: String?
  ) throws -> RunResult {
    if let target {
      guard let step = steps[target] else { throw WorkflowError.missingDependency }
      return RunResult(inputs: inputs, steps: steps, outputs: step.outputs, handoffs: [:])
    }
    var handoffs: [String: WorkflowHandoff] = [:]
    for edge in workflow.edges where edge.destination.node == "workflow" {
      let source = edge.source
      let files =
        source.node == "workflow" ? inputs[source.port] : steps[source.node]?.outputs[source.port]
      guard let files, let port = workflow.outputs[edge.destination.port] else {
        throw WorkflowError.missingDependency
      }
      try validateNames(files.keys, port: port, at: edge.destination)
      handoffs[edge.destination.port] = WorkflowHandoff(
        source: source, destination: edge.destination, files: files)
    }
    return RunResult(
      inputs: inputs, steps: steps, outputs: handoffs.mapValues(\.files), handoffs: handoffs)
  }
}
