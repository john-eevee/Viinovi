package struct WorkflowDefinition: Codable, Equatable, Sendable {
  package struct Metadata: Codable, Equatable, Sendable {
    package let schemaVersion: Int
    package let id: String
    package let name: String
    package let description: String?
    package let author: String?
    package let license: String?
    package let url: String?
    package let version: String?
  }

  package struct Fingerprint: Codable, Equatable, Sendable {
    package let algorithm: String
    package let schemaVersion: UInt32
  }

  package struct Port: Codable, Equatable, Sendable {
    package let format: String
    package let fingerprint: Fingerprint?
    package let glob: String?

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

  package enum MicroVM: Codable, Equatable, Sendable {
    case image(String)
    case build(String)
  }

  package struct Step: Codable, Equatable, Sendable {
    package let microVM: String
    package let entrypoint: Entrypoint
    package let inputs: [String: Port]
    package let outputs: [String: Port]
  }

  package struct Endpoint: Codable, Hashable, Sendable, CustomStringConvertible {
    package let node: String
    package let port: String

    package var description: String { "\(node).\(port)" }
  }

  package struct Edge: Codable, Hashable, Sendable, CustomStringConvertible {
    package let source: Endpoint
    package let destination: Endpoint

    package var description: String { "\(source) -> \(destination)" }
  }

  package let workflow: Metadata
  package let inputs: [String: Port]
  package let outputs: [String: Port]
  package let microVMs: [String: MicroVM]
  package let steps: [String: Step]
  package let edges: [Edge]
}

extension WorkflowDefinition.MicroVM {
  package func encode(to encoder: any Encoder) throws {
    var values = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .image(let path): try values.encode(path, forKey: .image)
    case .build(let path): try values.encode(path, forKey: .build)
    }
  }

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
