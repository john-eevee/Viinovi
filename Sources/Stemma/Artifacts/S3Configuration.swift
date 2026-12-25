import Foundation
import SotoSignerV4

struct S3Configuration: Decodable, Sendable {
  let endpoint: String
  let bucket: String
  let region: String
  let pathStyle: Bool
  let uploadTTLSeconds: Int
  let catalogPath: String

  func bucketURL() throws -> URL {
    guard var components = URLComponents(string: endpoint),
      let host = components.host, !host.isEmpty,
      components.scheme == "https" || components.scheme == "http",
      components.user == nil, components.password == nil,
      components.query == nil, components.fragment == nil,
      components.path.isEmpty || components.path == "/",
      bucket.wholeMatch(of: /[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]/) != nil,
      !bucket.contains(".."), region.wholeMatch(of: /[a-zA-Z0-9-]+/) != nil,
      (1...604800).contains(uploadTTLSeconds), !catalogPath.isEmpty, catalogPath != ":memory:"
    else { throw S3Error.invalidConfiguration }
    components.path = pathStyle ? "/\(bucket)" : ""
    if !pathStyle { components.host = "\(bucket).\(host)" }
    guard let url = components.url else { throw S3Error.invalidConfiguration }
    return url
  }

  func credentials(environment: [String: String]) throws -> StaticCredential {
    guard let key = environment["AWS_ACCESS_KEY_ID"], key.wholeMatch(of: /[a-zA-Z0-9_-]+/) != nil,
      let secret = environment["AWS_SECRET_ACCESS_KEY"], !secret.isEmpty,
      environment["AWS_SESSION_TOKEN"]?.isEmpty != true
    else { throw S3Error.missingCredentials }
    return StaticCredential(
      accessKeyId: key, secretAccessKey: secret, sessionToken: environment["AWS_SESSION_TOKEN"]
    )
  }
}

enum S3Error: Error {
  case invalidConfiguration
  case missingCredentials
  case unsupportedDigest
  case invalidLocation
  case missingVersion
  case invalidMetadata
  case missingObject
  case uploadMismatch
  case unavailable
}
