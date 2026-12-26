import AsyncHTTPClient
import Hummingbird
import Logging
import ServiceLifecycle

enum ServerError: Error, CustomStringConvertible {
  case invalidPort

  var description: String {
    "The server port must be an integer from 1 to 65535"
  }
}

/// Run the local HTTP service until it receives a shutdown signal.
public func serve(environment: [String: String]) async throws {
  // Never forward signed requests to a redirect target.
  var configuration = HTTPClient.Configuration(redirectConfiguration: .disallow)
  configuration.timeout.read = .seconds(120)
  let client = HTTPClient(configuration: configuration)
  do {
    let app = try await makeApplication(environment: environment) { request in
      try await executeS3Request(request, client: client)
    }
    try await app.runService()
  } catch {
    try await client.shutdown()
    throw error
  }
  try await client.shutdown()
}

func makeApplication(
  environment: [String: String],
  execute: @escaping S3ArtifactStorage.Execute = {
    try await executeS3Request($0, client: .shared)
  }
) async throws -> some ApplicationProtocol {
  let configuration = try await ServerConfiguration.load(environment: environment)

  let router = Router()
  router.addMiddleware {
    LogRequestsMiddleware(.info)
    MetricsMiddleware()
  }
  router.get("health") { _, _ in "ok" }

  var services: [any Service] = []
  if let config = configuration.storage {
    let storage = try S3ArtifactStorage(
      configuration: config, environment: environment, execute: execute
    )
    let repository = try SQLiteArtifactRepository(path: config.catalogPath)
    let uploads = ArtifactUploads(storage: storage, repository: repository)
    uploads.addRoutes(to: router)
    services.append(uploads)
    let dispatcher = LocalFingerprintDispatcher(repository: repository, storage: storage)
    let catalog = ArtifactCatalog(repository: repository, storage: storage, dispatcher: dispatcher)
    catalog.addFingerprintRoutes(to: router)
    services.append(dispatcher)
  }

  return Application(
    router: router,
    configuration: .init(address: .hostname("127.0.0.1", port: configuration.port)),
    services: services,
    logger: Logger(label: "stemma")
  )
}

private func executeS3Request(
  _ request: HTTPClientRequest, client: HTTPClient
) async throws -> HTTPClientResponse {
  // Large verification reads can take hours. Limit idle time rather than total duration.
  if request.method == .GET { return try await client.execute(request, deadline: .distantFuture) }
  return try await client.execute(request, timeout: .seconds(request.method == .POST ? 900 : 30))
}
