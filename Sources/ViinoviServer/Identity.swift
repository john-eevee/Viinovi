import AsyncHTTPClient
import Foundation
import Hummingbird
import JWTKit

struct IdentityConfiguration: Decodable, Sendable {
  let issuer: String
  let audience: String
  let algorithms: [String]
  let legacySubject: String

  func owner(_ subject: String) -> String {
    // Length-prefix the issuer so a subject cannot alias another issuer.
    "\(issuer.utf8.count):\(issuer)\(subject)"
  }
}

struct APIContext: RequestContext {
  var coreContext: CoreRequestContextStorage
  var owner = ""
  var expires = Date.distantFuture
  var maxUploadSize: Int { 8 * 1024 * 1024 }

  init(source: Source) {
    coreContext = .init(source: source)
  }
}

struct Authentication: RouterMiddleware {
  let verify: @Sendable (String) async throws -> (owner: String, expires: Date)

  func handle(
    _ request: Request, context: APIContext, next: (Request, APIContext) async throws -> Response
  ) async throws -> Response {
    if request.uri.path == "/health" { return try await next(request, context) }
    guard let value = request.headers[.authorization], value.count <= 16384,
      value.prefix(7).lowercased() == "bearer ", value.count > 7
    else { throw HTTPError(.unauthorized) }
    var context = context
    let identity = try await verify(String(value.dropFirst(7)))
    context.owner = identity.owner
    context.expires = identity.expires
    var response = try await next(request, context)
    response.headers[.cacheControl] = "no-store"
    return response
  }
}

struct AccessToken: JWTPayload {
  let iss: String
  let sub: String
  let aud: AudienceClaim
  let exp: ExpirationClaim
  let nbf: NotBeforeClaim?

  func verify(using algorithm: some JWTAlgorithm) throws {
    try exp.verifyNotExpired()
    try nbf?.verifyNotBefore()
  }
}

private struct Discovery: Decodable {
  let issuer: String
  let jwksURI: String

  enum CodingKeys: String, CodingKey {
    case issuer
    case jwksURI = "jwks_uri"
  }
}

actor IdentityProvider {
  private let settings: IdentityConfiguration
  private let fetch: @Sendable (String) async throws -> Data
  private var keys: JWKS?
  private var refreshed = Date.distantPast
  private var refresh: Task<JWKS, Error>?

  init(
    settings: IdentityConfiguration, fetch: @escaping @Sendable (String) async throws -> Data
  ) throws {
    guard Self.https(settings.issuer), !settings.algorithms.isEmpty,
      Set(settings.algorithms).isSubset(of: ["RS256", "RS384", "RS512", "ES256", "ES384", "ES512"]),
      !settings.legacySubject.isEmpty, !settings.audience.isEmpty
    else { throw ServerError.invalidIdentity }
    self.settings = settings
    self.fetch = fetch
  }

  private static func https(_ value: String) -> Bool {
    guard let url = URLComponents(string: value) else { return false }
    return url.scheme == "https" && url.host != nil && url.user == nil && url.password == nil
      && url.fragment == nil && url.query == nil
  }

  private func loadKeys() async throws -> JWKS {
    if let refresh { return try await refresh.value }
    let task = Task {
      let url =
        settings.issuer + (settings.issuer.hasSuffix("/") ? "" : "/")
        + ".well-known/openid-configuration"
      let discovery = try JSONDecoder().decode(Discovery.self, from: try await fetch(url))
      guard discovery.issuer == settings.issuer, Self.https(discovery.jwksURI) else {
        throw ServerError.invalidIdentity
      }
      return try JSONDecoder().decode(JWKS.self, from: try await fetch(discovery.jwksURI))
    }
    refresh = task
    defer { refresh = nil }
    let loaded = try await task.value
    keys = loaded
    refreshed = Date()
    return loaded
  }

  func verify(_ token: String) async throws -> (owner: String, expires: Date) {
    let header: JWTHeader
    do {
      header = try DefaultJWTParser().parse(Array(token.utf8), as: AccessToken.self).header
    } catch { throw HTTPError(.unauthorized) }
    guard let kid = header.kid, !kid.isEmpty, let alg = header.alg,
      settings.algorithms.contains(alg), header.fields["crit"] == nil,
      let type = header.typ?.lowercased(), ["at+jwt", "application/at+jwt"].contains(type)
    else { throw HTTPError(.unauthorized) }

    let jwks: JWKS
    do {
      let age = Date().timeIntervalSince(refreshed)
      if let keys, age < 300, age < 10 || keys.find(identifier: kid)?.isEmpty == false {
        jwks = keys
      } else {
        jwks = try await loadKeys()
      }
    } catch { throw HTTPError(.serviceUnavailable) }

    let matches = jwks.find(identifier: kid) ?? []
    guard matches.count == 1, let key = matches.first, key.privateExponent == nil,
      key.algorithm == nil || key.algorithm?.rawValue == alg
    else { throw HTTPError(.unauthorized) }
    do {
      let collection = try await JWTKeyCollection().add(jwk: key)
      let claims = try await collection.verify(token, as: AccessToken.self)
      try claims.aud.verifyIntendedAudience(includes: settings.audience)
      guard claims.iss == settings.issuer, !claims.sub.isEmpty else {
        throw HTTPError(.unauthorized)
      }
      return (settings.owner(claims.sub), claims.exp.value)
    } catch { throw HTTPError(.unauthorized) }
  }
}
