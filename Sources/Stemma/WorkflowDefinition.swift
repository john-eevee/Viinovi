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
    let glob: String?

    init(format: String, fingerprint: Fingerprint?, glob: String? = nil) {
      self.format = format
      self.fingerprint = fingerprint
      self.glob = glob
    }

    var profile: FingerprintProfile? {
      fingerprint.map {
        FingerprintProfile(format: format, algorithm: $0.algorithm, schemaVersion: $0.schemaVersion)
      }
    }

    /// Every produced file needs a reference before it can be handed off.
    var outputProfile: FingerprintProfile {
      profile ?? FingerprintProfile(format: format, algorithm: "structural", schemaVersion: 1)
    }
  }

  enum MicroVM: Decodable, Equatable, Sendable {
    case image(String)
    case build(String)
  }

  struct Step: Decodable, Sendable {
    let microVM: String
    let entrypoint: Entrypoint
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
  let microVMs: [String: MicroVM]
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

extension WorkflowDefinition.MicroVM {
  private enum CodingKeys: String, CodingKey {
    case image, build
  }

  init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    let image = try values.decodeIfPresent(String.self, forKey: .image)
    let build = try values.decodeIfPresent(String.self, forKey: .build)
    switch (image, build) {
    case (let path?, nil) where path.contains(where: { !$0.isWhitespace }):
      self = .image(path)
    case (nil, let path?) where path.contains(where: { !$0.isWhitespace }):
      self = .build(path)
    default:
      throw DecodingError.dataCorrupted(
        .init(codingPath: decoder.codingPath, debugDescription: "Expected one image or build path"))
    }
  }
}

extension WorkflowDefinition.Edge {
  enum CodingKeys: String, CodingKey {
    case source = "from"
    case destination = "to"
  }
}
