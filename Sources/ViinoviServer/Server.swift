import AsyncHTTPClient
import Foundation
import Hummingbird
import Logging
import ServiceLifecycle
import ViinoviAdapters
import ViinoviCore

/// Errors raised while resolving server settings or starting the local service.
enum ServerError: Error, CustomStringConvertible {
  /// The resolved server port is not an integer from `1` to `65535`.
  case invalidPort
  case invalidIdentity
  case invalidGrace
  case invalidEventRetention

  /// A human-readable description of the error.
  var description: String {
    switch self {
    case .invalidPort: "The server port must be an integer from 1 to 65535"
    case .invalidGrace: "Deletion grace must be between one second and one year"
    case .invalidEventRetention: "Event retention must be a positive number of seconds"
    case .invalidIdentity: "Storage requires a valid OpenID Connect identity configuration"
    }
  }
}

/// Run the local HTTP service until it receives a shutdown signal.
///
/// Builds configuration from ``environment`` and serves the routes registered by
/// ``makeApplication(environment:execute:)`` on `127.0.0.1` until ServiceLifecycle delivers
/// a graceful shutdown signal. Signed storage requests use a dedicated `HTTPClient` whose
/// redirect handling is disabled so a redirect can never forward a signed request, including
/// its authorization headers, to another host. The client's read timeout is 120 seconds and
/// long verification reads use no total deadline; see ``executeS3Request(_:client:)``.
///
/// The client is shut down on every exit path: after graceful shutdown, and before rethrowing
/// an error from application setup or service execution.
///
/// - Parameter environment: Environment dictionary used to load the Pkl module and overrides,
///   typically the process environment.
/// - Throws: ``ServerError/invalidPort`` or Pkl evaluation and decoding errors from
///   ``ServerConfiguration/load(environment:)``, storage, repository or route setup errors,
///   binding failures, service lifecycle errors, or request transport errors surfaced during
///   shutdown.
func serve(environment: [String: String]) async throws {
  // Never forward signed requests to a redirect target.
  var configuration = HTTPClient.Configuration(redirectConfiguration: .disallow)
  configuration.timeout.read = .seconds(120)
  let client = HTTPClient(configuration: configuration)
  do {
    let app = try await makeApplication(
      environment: environment,
      execute: { request in
        try await executeS3Request(request, client: client)
      })
    try await app.runService()
  } catch {
    try await client.shutdown()
    throw error
  }
  try await client.shutdown()
}

/// Build the Hummingbird application and service graph for the local server.
///
/// Loads settings with ``ServerConfiguration/load(environment:)`` and registers request
/// logging and metrics middleware on the root router. `GET /health` always returns the
/// plain-text body `ok`. When storage is configured, the application also registers the
/// authenticated upload, artifact, fingerprint and workflow routes.
/// Without storage, only the health route and middleware are exposed.
///
/// The server starts cleanup and fingerprint services and an optional workflow worker.
/// ``ArtifactUploads`` retries redundant storage version cleanup every 60 seconds, and
/// ``LocalFingerprintDispatcher`` owns the catalog's exclusive fingerprint worker lock and
/// drains queued verification jobs. The server binds only to loopback `127.0.0.1` on the
/// configured port and logs under the label `viinovi`.
///
/// - Parameters:
///   - environment: Environment dictionary used to load the configuration and credentials.
///   - identityFetch: Optional discovery and key transport for tests.
///   - testExecutor: Optional injected executor for integration tests.
///   - execute: Transport used for signed S3 requests. The default uses
///     ``executeS3Request(_:client:)`` with the shared async HTTP client; tests inject a stub
///     bucket to exercise storage flows without network access.
/// - Returns: The configured application, ready to run or test.
/// - Throws: ``ServerError/invalidPort`` or Pkl evaluation and decoding errors from
///   ``ServerConfiguration/load(environment:)``, plus failures constructing the S3 storage
///   connector, opening the SQLite catalog or registering routes.
func makeApplication(
  environment: [String: String],
  identityFetch: (@Sendable (String) async throws -> Data)? = nil,
  testExecutor: (any WorkflowStepExecutor)? = nil,
  execute: @escaping S3ArtifactStorage.Execute = {
    try await executeS3Request($0, client: .shared)
  }
) async throws -> some ApplicationProtocol {
  let configuration = try await ServerConfiguration.load(environment: environment)

  let router = Router(context: APIContext.self)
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
    guard let identity = configuration.identity else { throw ServerError.invalidIdentity }
    let provider = try IdentityProvider(settings: identity, fetch: identityFetch ?? fetchIdentity)
    router.add(middleware: Authentication(verify: provider.verify))
    let repository = try SQLiteArtifactRepository(
      path: config.catalogPath, legacyOwner: identity.owner(identity.legacySubject),
      eventRetentionSeconds: configuration.eventRetentionSeconds)
    let uploads = ArtifactUploads(storage: storage, repository: repository)
    services.append(uploads)
    let dispatcher = LocalFingerprintDispatcher(repository: repository, storage: storage)
    let catalog = ArtifactCatalog(repository: repository, storage: storage, dispatcher: dispatcher)
    let worker = WorkflowWorker(
      repository: repository, storage: storage, catalog: catalog, runner: configuration.runner,
      executor: testExecutor)
    let api = API(
      repository: repository, storage: storage, catalog: catalog,
      grace: configuration.deletionGraceSeconds ?? 604800, worker: worker)
    api.addUploadRoutes(to: router)
    api.addFingerprintRoutes(to: router)
    api.addFingerprintHistory(to: router)
    api.addAssetRoutes(to: router)
    api.addWorkflowRoutes(to: router)
    if configuration.runner != nil || testExecutor != nil { services.append(worker) }
    services.append(dispatcher)
  }

  return Application(
    router: router,
    configuration: .init(address: .hostname("127.0.0.1", port: configuration.port)),
    services: services,
    logger: Logger(label: "viinovi")
  )
}

/// Send a signed S3 provider request through an async HTTP client.
///
/// `GET` requests use a distant deadline because streaming verification reads can take
/// hours; the client's read timeout limits idle time instead of total duration. Other
/// requests use a total-request timeout of 900 seconds for `POST` operations such as
/// multipart upload completion, and 30 seconds for all remaining methods.
///
/// - Parameters:
///   - request: The signed HTTP request to send.
///   - client: The HTTP client that performs the transfer.
/// - Returns: The provider response.
/// - Throws: Transport errors, timeout errors or client shutdown errors from
///   `HTTPClient.execute`.
private func executeS3Request(
  _ request: HTTPClientRequest, client: HTTPClient
) async throws -> HTTPClientResponse {
  // Large verification reads can take hours. Limit idle time rather than total duration.
  if request.method == .GET { return try await client.execute(request, deadline: .distantFuture) }
  return try await client.execute(request, timeout: .seconds(request.method == .POST ? 900 : 30))
}

private func fetchIdentity(_ url: String) async throws -> Data {
  let client = HTTPClient(configuration: .init(redirectConfiguration: .disallow))
  do {
    let response = try await client.execute(HTTPClientRequest(url: url), timeout: .seconds(5))
    guard response.status == .ok else { throw ServerError.invalidIdentity }
    let bytes = try await response.body.collect(upTo: 1024 * 1024)
    try await client.shutdown()
    return Data(bytes.readableBytesView)
  } catch {
    try await client.shutdown()
    throw error
  }
}
