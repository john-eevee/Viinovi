import Hummingbird
import Logging

enum ServerError: Error, CustomStringConvertible {
  case invalidPort

  var description: String {
    "The server port must be an integer from 1 to 65535"
  }
}

func makeApplication(environment: [String: String]) async throws -> some ApplicationProtocol {
  let configuration = try await ServerConfiguration.load(environment: environment)

  let router = Router()
  router.addMiddleware {
    LogRequestsMiddleware(.info)
    MetricsMiddleware()
  }
  router.get("health") { _, _ in "ok" }

  return Application(
    router: router,
    configuration: .init(address: .hostname("127.0.0.1", port: configuration.port)),
    logger: Logger(label: "stemma")
  )
}

/// Run the local HTTP service until it receives a shutdown signal.
public func serve(environment: [String: String]) async throws {
  let app = try await makeApplication(environment: environment)
  try await app.runService()
}
