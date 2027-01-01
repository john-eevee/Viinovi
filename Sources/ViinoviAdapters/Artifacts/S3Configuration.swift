import Foundation
import SotoSignerV4
import ViinoviCore

/// Storage settings for direct-to-S3 artifact uploads.
///
/// Values are decoded from the `S3Storage` class in `Config/ServerConfig.pkl` when the Pkl
/// server configuration defines `storage`. Credentials are not part of this type; they are
/// read from the process environment by ``credentials(environment:)``.
///
/// The endpoint must be reachable from both the server and uploading clients. Use HTTPS
/// outside local development, and configure the bucket with object versioning enabled.
package struct S3Configuration: Decodable, Sendable {
  /// Base origin of the S3 service, including scheme and optional port, with no bucket or
  /// path prefix.
  ///
  /// ``bucketURL()`` requires an `http` or `https` URL with a nonempty host and no user,
  /// password, query, fragment or non-root path.
  let endpoint: String
  /// Name of the existing, versioning-enabled bucket that receives artifact and fingerprint
  /// objects.
  ///
  /// ``bucketURL()`` requires a 3-to-63-character lowercase DNS-style name matching
  /// `[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]` that does not contain `..`.
  let bucket: String
  /// AWS signing region used for Signature Version 4 requests, such as `us-east-1`.
  ///
  /// ``bucketURL()`` requires one or more ASCII letters, digits or hyphens.
  let region: String
  /// Whether requests address the bucket in the URL path.
  ///
  /// When `true`, the bucket appears as the first path component (`https://host/bucket`).
  /// When `false`, the bucket is prepended to the hostname instead
  /// (`https://bucket.host`), which requires a provider that supports virtual-hosted-style
  /// bucket domains.
  let pathStyle: Bool
  /// Lifetime of presigned upload URLs in seconds.
  ///
  /// ``bucketURL()`` requires a value in the closed range `1...604800` (one second to seven
  /// days). Issued grants report the same value as their expiry and apply it to the
  /// presigned URL.
  let uploadTTLSeconds: Int
  /// Path to the persistent SQLite catalog file that records verified objects and uploads.
  ///
  /// ``bucketURL()`` rejects an empty path and the in-memory value `:memory:` because upload
  /// reservations and pinned versions must survive restarts. The parent directory must
  /// already exist.
  package let catalogPath: String

  /// Builds the bucket base URL used as both the storage namespace and request base.
  ///
  /// Validates all fields before constructing the URL. The endpoint must use `http` or
  /// `https`, have a nonempty host and carry no user, password, query, fragment or path
  /// other than `/`. The bucket must be a valid 3-to-63-character lowercase DNS-style name
  /// without `..`, the region must contain only ASCII letters, digits and hyphens, the
  /// upload TTL must be within `1...604800`, and the catalog path must be nonempty and not
  /// `:memory:`.
  ///
  /// With `pathStyle` enabled the bucket becomes the URL path (`/<bucket>`); otherwise the
  /// bucket is prepended as the host's first DNS label (`<bucket>.<host>`).
  ///
  /// - Returns: The validated bucket base URL, including any endpoint port.
  /// - Throws: ``S3Error/invalidConfiguration`` when any setting fails validation or the
  ///   resulting URL cannot be formed.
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

  /// Reads static AWS credentials from a process environment.
  ///
  /// `AWS_ACCESS_KEY_ID` must be present and contain only ASCII letters, digits, underscores
  /// or hyphens. `AWS_SECRET_ACCESS_KEY` must be present and nonempty. `AWS_SESSION_TOKEN`
  /// is optional; when the key is present its value must be nonempty and is attached to the
  /// returned credential, as with temporary role credentials. An empty or malformed value
  /// for any required field is rejected rather than ignored.
  ///
  /// - Parameter environment: Environment dictionary to read credentials from, such as the
  ///   process environment or a test fixture.
  /// - Returns: A static credential carrying the access key, secret and optional session
  ///   token, ready for SigV4 signing.
  /// - Throws: ``S3Error/missingCredentials`` when `AWS_ACCESS_KEY_ID` is absent or
  ///   malformed, `AWS_SECRET_ACCESS_KEY` is absent or empty, or `AWS_SESSION_TOKEN` is
  ///   present but empty.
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

/// Failures raised while configuring, signing and operating on S3-backed artifact storage.
///
/// Route handlers map these errors to HTTP responses through the `HTTPResponseError`
/// conformance in `ArtifactUploadRoutes.swift`: missing objects and upload mismatches become
/// conflicts, and all other cases become bad gateways.
package enum S3Error: Error {
  /// An S3 setting failed validation in ``S3Configuration/bucketURL()``, such as an
  /// unsupported endpoint, invalid bucket or region, out-of-range upload TTL, or unusable
  /// catalog path.
  case invalidConfiguration
  /// AWS credentials were absent or malformed: the access key or secret was missing or
  /// invalid, or an empty session token was supplied.
  case missingCredentials
  /// A download requested a digest or checksum algorithm other than `sha256`.
  case unsupportedDigest
  /// An artifact location could not be addressed: its revision is not a pinned S3 version,
  /// its storage namespace does not match this bucket, its key is empty or contains path
  /// traversal, or its URL could not be formed.
  case invalidLocation
  /// An object version could not be pinned because the S3 response omitted
  /// `x-amz-version-id`, returned an empty or `"null"` value, or the stored revision was not
  /// a version token, or a HEAD returned a different version than requested.
  case missingVersion
  /// S3 metadata or multipart state was malformed or inconsistent, such as an unparseable
  /// checksum header, a non-SHA-256 digest length, a missing content length, an oversized
  /// or out-of-order part listing, or a part page that fails to parse.
  case invalidMetadata
  /// The requested object, upload or part was not found in storage (HTTP 404).
  case missingObject
  /// An upload conflicted with storage or catalog state: conditional writes failed (HTTP
  /// 409 or 412), a byte count or SHA-256 differed from the expected value, a re-uploaded
  /// part had the wrong size, or assembled multipart bytes did not match the declared
  /// digest.
  case uploadMismatch
  /// Storage was temporarily unusable: the transport failed, the provider returned an
  /// unexpected HTTP status, or a response body was not fully written before use.
  case unavailable
}
