import Foundation
import Hummingbird
import JWTKit
import Testing

@testable import ViinoviServer

enum TestIdentity {
  static let issuer = "https://issuer.example"
  static let owner = "\(issuer.utf8.count):\(issuer)alice"
  static let key = ES256PrivateKey()

  static func fetch(_ url: String) throws -> Data {
    if url == issuer + "/.well-known/openid-configuration" {
      return try JSONEncoder().encode(["issuer": issuer, "jwks_uri": issuer + "/keys"])
    }
    try #require(url == issuer + "/keys")
    let parameters = try #require(key.publicKey.parameters)
    let publicKey = [
      "kid": "test", "alg": "ES256", "kty": "EC", "crv": "P-256",
      "x": parameters.x, "y": parameters.y,
    ]
    return try JSONEncoder().encode(["keys": [publicKey]])
  }

  static func headers(
    _ user: String = "alice", audience: String = "viinovi", type: String = "at+jwt",
    expires: TimeInterval = 3600, issuer: String = issuer
  ) async throws -> HTTPFields {
    let token = AccessToken(
      iss: issuer, sub: user, aud: .init(value: audience),
      exp: .init(value: Date().addingTimeInterval(expires)), nbf: nil)
    let keys = await JWTKeyCollection().add(ecdsa: key, kid: "test")
    var header = JWTHeader()
    header.typ = type
    let signed = try await keys.sign(token, kid: "test", header: header)
    return [.authorization: "Bearer " + signed]
  }
}
