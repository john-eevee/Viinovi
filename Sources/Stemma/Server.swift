import Configuration
import Hummingbird
import Logging

enum ServerError: Error, CustomStringConvertible {
  case invalidPort

  var description: String {
    "STEMMA_PORT must be an integer from 1 to 65535"
  }
}

func makeApplication(environment: [String: String]) throws -> some ApplicationProtocol {
  let configuration = ConfigReader(
    provider: EnvironmentVariablesProvider(environmentVariables: environment))
  let value = configuration.string(forKey: "stemma.port", default: "8080")
  guard let port = Int(value), (1...65535).contains(port) else {
    throw ServerError.invalidPort
  }

  let router = Router()
  router.addMiddleware {
    LogRequestsMiddleware(.info)
    MetricsMiddleware()
  }
  router.get("health") { _, _ in "ok" }

  return Application(
    router: router,
    configuration: .init(address: .hostname("127.0.0.1", port: port)),
    logger: Logger(label: "stemma")
  )
}

/// Run the local HTTP service until it receives a shutdown signal.
public func serve(environment: [String: String]) async throws {
  let app = try makeApplication(environment: environment)
  try await app.runService()
}
