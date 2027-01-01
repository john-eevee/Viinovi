package struct WorkflowDefinition: Decodable, Equatable, Sendable {
  struct Metadata: Decodable, Equatable, Sendable {
    let schemaVersion: Int
    let id: String
    let name: String
    let description: String?
    let author: String?
    let license: String?
    let url: String?
    let version: String?
  }

  struct Fingerprint: Decodable, Equatable, Sendable {
    let algorithm: String
    let schemaVersion: UInt32
  }

  struct Port: Decodable, Equatable, Sendable {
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

  package enum MicroVM: Decodable, Equatable, Sendable {
    case image(String)
    case build(String)
  }

  package struct Step: Decodable, Equatable, Sendable {
    let microVM: String
    package let entrypoint: Entrypoint
    let inputs: [String: Port]
    let outputs: [String: Port]
  }

  package struct Endpoint: Decodable, Hashable, Sendable, CustomStringConvertible {
    package let node: String
    package let port: String

    package var description: String { "\(node).\(port)" }
  }

  package struct Edge: Decodable, Hashable, Sendable, CustomStringConvertible {
    let source: Endpoint
    let destination: Endpoint

    package var description: String { "\(source) -> \(destination)" }
  }

  let workflow: Metadata
  let inputs: [String: Port]
  let outputs: [String: Port]
  let microVMs: [String: MicroVM]
  package let steps: [String: Step]
  let edges: [Edge]
}

extension WorkflowDefinition.MicroVM {
  private enum CodingKeys: String, CodingKey {
    case image, build
  }

  package init(from decoder: any Decoder) throws {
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
