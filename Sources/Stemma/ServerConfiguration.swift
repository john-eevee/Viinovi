import Configuration
import PklSwift

struct ServerConfiguration: Decodable, Sendable {
  let port: Int
  let storage: S3Configuration?

  static func load(environment: [String: String]) async throws -> Self {
    let reader = ConfigReader(
      provider: EnvironmentVariablesProvider(environmentVariables: environment))
    let defaults: Self
    if let path = reader.string(forKey: "stemma.config") {
      let options = EvaluatorOptions(
        allowedModules: ["file:", "pkl:"], allowedResources: [], timeout: .seconds(5))
      defaults = try await withEvaluator(options: options) { evaluator in
        try await evaluator.evaluateModule(source: .path(path), as: Self.self)
      }
    } else {
      defaults = Self(port: 8080, storage: nil)
    }

    let value = reader.string(forKey: "stemma.port", default: String(defaults.port))
    guard let port = Int(value), (1...65535).contains(port) else {
      throw ServerError.invalidPort
    }
    return Self(port: port, storage: defaults.storage)
  }
}
