import PklSwift

struct WorkflowDefinition: Decodable, Sendable {
  struct Header: Decodable, Sendable {
    let schemaVersion: Int
    let id: String
    let name: String
    let description: String?
  }

  struct Fingerprint: Decodable, Sendable {
    let algorithm: String
    let schemaVersion: UInt32
  }

  struct Port: Decodable, Sendable {
    let format: String
    let fingerprint: Fingerprint?

    var profile: FingerprintProfile? {
      fingerprint.map {
        FingerprintProfile(format: format, algorithm: $0.algorithm, schemaVersion: $0.schemaVersion)
      }
    }
  }

  struct Step: Decodable, Sendable {
    let inputs: [String: Port]
    let outputs: [String: Port]
  }

  struct Endpoint: Decodable, Hashable, Sendable, CustomStringConvertible {
    let node: String
    let port: String

    var description: String { "\(node).\(port)" }
  }

  struct Edge: Decodable, Hashable, Sendable, CustomStringConvertible {
    let source: Endpoint
    let destination: Endpoint

    var description: String { "\(source) -> \(destination)" }
  }

  let header: Header
  let inputs: [String: Port]
  let outputs: [String: Port]
  let steps: [String: Step]
  let edges: [Edge]

  static func load(path: String) async throws -> Self {
    let options = EvaluatorOptions(
      allowedModules: ["file:", "pkl:"], allowedResources: [], timeout: .seconds(5))
    let definition = try await withEvaluator(options: options) { evaluator in
      try await evaluator.evaluateModule(source: .path(path), as: Self.self)
    }
    try definition.validate()
    return definition
  }
}

extension WorkflowDefinition.Edge {
  enum CodingKeys: String, CodingKey {
    case source = "from"
    case destination = "to"
  }
}
