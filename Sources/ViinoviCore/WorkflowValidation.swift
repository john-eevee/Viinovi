extension WorkflowDefinition {
  package enum ValidationError: Error, Equatable, CustomStringConvertible {
    case invalidMetadata
    case reservedStep
    case invalidEntrypoint(String)
    case unknownMicroVM(step: String, name: String)
    case invalidPort(Endpoint)
    case invalidSelector(Endpoint)
    case unsupportedProfile(Endpoint)
    case unknownSource(Endpoint)
    case unknownDestination(Endpoint)
    case duplicate(Edge)
    case competingSources(Endpoint)
    case missingSource(Endpoint)
    case formatMismatch(Edge)
    case profileMismatch(Edge)
    case cycle([String])

    package var description: String {
      switch self {
      case .invalidMetadata: "Expected schema version 1 and a nonempty workflow ID and name"
      case .reservedStep: "The step name 'workflow' is reserved for workflow inputs and outputs"
      case .invalidEntrypoint(let step): "Invalid entrypoint for step '\(step)'"
      case .unknownMicroVM(let step, let name):
        "Step '\(step)' references unknown microVM '\(name)'"
      case .invalidPort(let port): "Expected nonempty node, port and format for \(port)"
      case .invalidSelector(let port): "Invalid file name or glob for \(port)"
      case .unsupportedProfile(let port): "Unsupported fingerprint profile for \(port)"
      case .unknownSource(let port): "Unknown source \(port)"
      case .unknownDestination(let port): "Unknown destination \(port)"
      case .duplicate(let edge): "Duplicate edge \(edge)"
      case .competingSources(let port): "Multiple sources for \(port)"
      case .missingSource(let port): "Missing source for \(port)"
      case .formatMismatch(let edge): "Incompatible file formats on \(edge)"
      case .profileMismatch(let edge): "Incompatible fingerprint profiles on \(edge)"
      case .cycle(let path): "Cycle through \(path.joined(separator: " -> "))"
      }
    }
  }

  package func validate() throws {
    guard workflow.schemaVersion == 1, !workflow.id.isEmpty, !workflow.name.isEmpty else {
      throw ValidationError.invalidMetadata
    }
    try validateSteps()

    // At the boundary a workflow input supplies a file and a workflow output receives one.
    let sources = try ports(at: \.outputs, boundary: inputs)
    let destinations = try ports(at: \.inputs, boundary: outputs)
    var incoming: [Endpoint: Edge] = [:]
    var successors: [String: [String]] = [:]
    for edge in edges {
      guard let source = sources[edge.source] else {
        throw ValidationError.unknownSource(edge.source)
      }
      guard let target = destinations[edge.destination] else {
        throw ValidationError.unknownDestination(edge.destination)
      }
      if let previous = incoming[edge.destination] {
        if previous == edge { throw ValidationError.duplicate(edge) }
        throw ValidationError.competingSources(edge.destination)
      }
      try checkCompatibility(edge, source: source, target: target)
      incoming[edge.destination] = edge
      if edge.source.node != "workflow", edge.destination.node != "workflow" {
        successors[edge.source.node, default: []].append(edge.destination.node)
      }
    }
    for endpoint in destinations.keys where incoming[endpoint] == nil {
      throw ValidationError.missingSource(endpoint)
    }
    try checkCycles(successors)
  }

  private func validateSteps() throws {
    guard steps["workflow"] == nil else { throw ValidationError.reservedStep }
    for (name, step) in steps {
      guard microVMs[step.microVM] != nil else {
        throw ValidationError.unknownMicroVM(step: name, name: step.microVM)
      }
      guard step.entrypoint.isValid else { throw ValidationError.invalidEntrypoint(name) }
    }
  }

  private func checkCompatibility(_ edge: Edge, source: Port, target: Port) throws {
    guard source.format == target.format else { throw ValidationError.formatMismatch(edge) }
    let supplied = edge.source.node == "workflow" ? source.profile : source.outputProfile
    if let required = target.profile, required != supplied {
      throw ValidationError.profileMismatch(edge)
    }
  }

  private func ports(
    at direction: KeyPath<Step, [String: Port]>, boundary: [String: Port]
  ) throws -> [Endpoint: Port] {
    var nodes = steps.mapValues { $0[keyPath: direction] }
    nodes["workflow"] = boundary
    var result: [Endpoint: Port] = [:]
    for (node, ports) in nodes {
      for (name, port) in ports {
        let endpoint = Endpoint(node: node, port: name)
        guard !node.isEmpty, !name.isEmpty, !port.format.isEmpty else {
          throw ValidationError.invalidPort(endpoint)
        }
        let isStepOutput = direction == \.outputs && node != "workflow"
        guard OutputSelector.isSafeName(name), OutputSelector(port: name, glob: port.glob) != nil
        else {
          throw ValidationError.invalidSelector(endpoint)
        }
        let profile = isStepOutput ? port.outputProfile : port.profile
        if let profile, profile.specification == nil {
          throw ValidationError.unsupportedProfile(endpoint)
        }
        result[endpoint] = port
      }
    }
    return result
  }

  // Keep the active path explicitly so long chains do not exhaust the call stack.
  private func checkCycles(_ successors: [String: [String]]) throws {
    var finished: Set<String> = []
    for start in steps.keys.sorted() where !finished.contains(start) {
      var path = [start]
      var positions = [start: 0]
      var nextIndex = [0]
      while let node = path.last {
        let children = successors[node] ?? []
        let index = nextIndex[path.count - 1]
        if index == children.count {
          finished.insert(node)
          positions[node] = nil
          path.removeLast()
          nextIndex.removeLast()
          continue
        }
        nextIndex[path.count - 1] += 1
        let child = children[index]
        if let position = positions[child] {
          throw ValidationError.cycle(Array(path[position...]) + [child])
        }
        if !finished.contains(child) {
          positions[child] = path.count
          path.append(child)
          nextIndex.append(0)
        }
      }
    }
  }
}
