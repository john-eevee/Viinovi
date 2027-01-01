import AsyncHTTPClient
import Crypto
import Foundation
import NIOHTTP1
import SotoSignerV4
import ViinoviCore

import _NIOFileSystem

/// S3 objects are pinned by version ID. A key alone can change after a signed PUT.
///
/// Presigned uploads require content checksum headers and `If-None-Match: *`. Reads,
/// metadata and deletion always address a specific `versionId`, so the bucket must keep
/// object versions and return a usable `x-amz-version-id` header.
package struct S3ArtifactStorage: ArtifactStorage {
  /// Executes a signed HTTP request and returns the provider response.
  ///
  /// Injecting the transport lets callers and tests substitute request handling without
  /// changing signing or URL construction.
  package typealias Execute = @Sendable (HTTPClientRequest) async throws -> HTTPClientResponse

  /// The bucket base URL used as both the storage namespace identifier and request base.
  let bucket: URL
  /// The SigV4 signer for the configured region and credentials.
  let signer: AWSSigner
  /// Lifetime of signed upload URLs in seconds, from `uploadTTLSeconds`.
  let ttl: Int
  /// The transport that sends signed requests.
  private let execute: Execute

  /// Creates an S3 connector from configuration and credential environment variables.
  ///
  /// Builds the bucket URL and SigV4 signer once. Credentials are read from
  /// `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and optional `AWS_SESSION_TOKEN`.
  ///
  /// - Parameters:
  ///   - configuration: S3 endpoint, bucket, region, path-style and upload TTL settings.
  ///   - environment: Process environment supplying the AWS credentials.
  ///   - execute: Transport that sends signed requests.
  /// - Throws: `S3Error.invalidConfiguration` when the endpoint, bucket, region, TTL or
  ///   catalog path is invalid, or `S3Error.missingCredentials` when credentials are absent
  ///   or malformed.
  package init(
    configuration: S3Configuration, environment: [String: String], execute: @escaping Execute
  ) throws {
    bucket = try configuration.bucketURL()
    signer = AWSSigner(
      credentials: try configuration.credentials(environment: environment),
      name: "s3", region: configuration.region
    )
    ttl = configuration.uploadTTLSeconds
    self.execute = execute
  }

  /// Creates a presigned single-PUT upload for an artifact object.
  ///
  /// The signed URL binds the expected SHA-256 checksum, `If-None-Match: *` and the SHA-256
  /// checksum algorithm for `ttl`. The same headers are returned for the client to send
  /// unchanged. The object key is derived from `id`.
  ///
  /// - Parameters:
  ///   - upload: The expected whole-file digest and byte count supplied by the client.
  ///   - id: The reservation identifier whose key the client uploads to.
  /// - Returns: The presigned PUT URL, required headers and expiry in seconds.
  /// - Throws: `S3Error.invalidLocation` if the derived key or URL cannot be formed.
  package func presign(_ upload: ArtifactUpload, id: ArtifactID) throws -> SignedUpload {
    let headers = [
      "x-amz-sdk-checksum-algorithm": "SHA256",
      "x-amz-checksum-sha256": upload.sha256.base64EncodedString(),
      "if-none-match": "*",
    ]
    let url = try objectURL(key: objectKey(id))
    let signed = signer.signURL(
      url: url, method: .PUT, headers: HTTPHeaders(headers.map { ($0.key, $0.value) }),
      body: .unsignedPayload, expires: .seconds(Int64(ttl))
    )
    return SignedUpload(
      uploadID: id.rawValue, url: signed, headers: headers, expiresInSeconds: ttl
    )
  }

  /// A signed grant already contains its authorization. Stream only the granted range.
  package func putFile(
    _ file: URL, to url: URL, headers: [String: String] = [:], range: Range<Int64>
  ) async throws {
    try await FileSystem.shared.withFileHandle(
      forReadingAt: FilePath(file.path), options: .init(followSymbolicLinks: false)
    ) { handle in
      var request = HTTPClientRequest(url: url.absoluteString)
      request.method = .PUT
      request.headers = HTTPHeaders(headers.map { ($0.key, $0.value) })
      request.body = .stream(handle.readChunks(in: range), length: .known(Int64(range.count)))
      let response = try await execute(request)
      guard response.status == .ok else { throw S3Error.uploadMismatch }
    }
  }

  /// Confirms a single-PUT upload and pins the observed object version.
  ///
  /// Only completion may look up the latest version. Persist the version returned
  /// by the same HEAD that supplied the checksum and size.
  ///
  /// The HEAD request requires a comparable whole-object SHA-256 checksum equal to
  /// `upload.sha256` and a content length equal to `upload.byteCount`. The returned
  /// registration starts without a fingerprint reference.
  ///
  /// - Parameters:
  ///   - upload: The expected upload identity to match.
  ///   - id: The reservation identifier used to derive the object key.
  /// - Returns: A registration bound to the returned pinned version and checksum.
  /// - Throws: `S3Error.missingVersion` when HEAD has no usable version, `.invalidMetadata`
  ///   for a malformed checksum, `.uploadMismatch` when the checksum or length differs,
  ///   `.missingObject` when the object is absent, or `.unavailable` for transport or
  ///   provider failures.
  package func confirm(
    _ upload: ArtifactUpload, id: ArtifactID
  ) async throws -> ArtifactRegistration {
    let key = objectKey(id)
    let headers = try await request(.HEAD, key: key).headers
    let location = try location(key: key, headers: headers)
    guard let checksum = try checksum(headers),
      checksum.bytes == upload.sha256,
      headers.first(name: "content-length").flatMap(UInt64.init) == upload.byteCount
    else { throw S3Error.uploadMismatch }
    return ArtifactRegistration(
      blob: .init(location: location, digest: checksum, byteCount: upload.byteCount),
      originalName: upload.originalName, storageChecksum: checksum, fingerprint: nil
    )
  }

  /// Reads the HEAD metadata for a pinned S3 object version.
  ///
  /// - Parameter location: The pinned location to read; its storage must match this
  ///   connector's bucket and its revision must be a valid version ID.
  /// - Returns: The requested location and an optional comparable whole-object checksum
  ///   from the provider.
  /// - Throws: `S3Error.invalidLocation` for an unpinned or foreign location, `.missingVersion`
  ///   when S3 returns no usable version ID, `ArtifactCatalogError.storageLocationMismatch`
  ///   when the returned version differs, `.invalidMetadata` for a malformed checksum,
  ///   `.missingObject`, `.unavailable`, or `CancellationError`.
  package func metadata(for location: ArtifactLocation) async throws -> ArtifactStorageMetadata {
    let response = try await read(.HEAD, location: location)
    return ArtifactStorageMetadata(location: location, checksum: try checksum(response.headers))
  }

  /// Checks whether the pinned object still matches a previously verified blob.
  ///
  /// A pinned multipart version already passed a full streaming SHA-256 check. Its composite
  /// provider checksum cannot be compared to the byte digest. A missing provider checksum
  /// therefore only requires the content length to match `blob.byteCount`; a present
  /// comparable checksum must also equal `blob.digest`.
  ///
  /// - Parameter blob: The pinned location, digest and byte count to revalidate.
  /// - Returns: `true` if the object still has the expected length and any comparable
  ///   checksum matches; `false` if the object is missing or its length differs.
  /// - Throws: `S3Error.invalidLocation` for an unpinned or foreign location, `.missingVersion`,
  ///   `.invalidMetadata` for a missing length or malformed checksum, `.unavailable`, or
  ///   `CancellationError`.
  package func matches(_ blob: ArtifactBlob) async throws -> Bool {
    do {
      let headers = try await read(.HEAD, location: blob.location).headers
      guard let size = headers.first(name: "content-length").flatMap(UInt64.init) else {
        throw S3Error.invalidMetadata
      }
      guard size == blob.byteCount else { return false }
      return try checksum(headers).map { $0 == blob.digest } ?? true
    } catch S3Error.missingObject {
      return false
    }
  }

  /// Deletes one queued redundant object version.
  ///
  /// Only a pinned, non-null version in this bucket under the `artifacts/` prefix is
  /// eligible. A missing object is treated as already deleted because an earlier attempt may
  /// have succeeded before a restart.
  ///
  /// - Parameter location: The pinned object version to delete.
  /// - Throws: `S3Error.invalidLocation` when the location is not an eligible pinned version
  ///   in this bucket under `artifacts/`, or transport or provider errors from the DELETE
  ///   request. Missing objects are ignored.
  package func deleteRedundant(_ location: ArtifactLocation) async throws {
    guard location.storage == bucket.absoluteString, location.key.hasPrefix("artifacts/"),
      case .version(let version) = location.revision, !version.isEmpty, version != "null"
    else { throw S3Error.invalidLocation }
    do {
      _ = try await request(
        .DELETE, key: location.key, query: [.init(name: "versionId", value: version)])
    } catch S3Error.missingObject {
      // A previous deletion may have succeeded before the server restarted.
    }
  }

  /// Streams a pinned object version into a new destination while computing its SHA-256.
  ///
  /// Only `sha256` is supported for the byte digest, and the optional checksum algorithm
  /// must also be `sha256` or absent. Bytes are written as they arrive and hashed in one
  /// pass. The destination must not already exist; a failed transfer leaves no partial file
  /// visible. When `checksumAlgorithm` is `sha256`, the computed digest is also returned as
  /// the storage checksum.
  ///
  /// - Parameters:
  ///   - location: The pinned object version to download.
  ///   - destination: The file URL to create and write the artifact bytes to.
  ///   - digestAlgorithm: The digest algorithm for the returned byte digest; must be
  ///     `sha256`.
  ///   - checksumAlgorithm: An optional whole-object checksum algorithm; must be `sha256` or
  ///     `nil`.
  /// - Returns: The observed location, digest, byte count and optional storage checksum.
  /// - Throws: `S3Error.unsupportedDigest` for another algorithm, `.invalidLocation`,
  ///   `.missingVersion`, `.missingObject`, `.invalidMetadata`, `.unavailable`,
  ///   `ArtifactCatalogError.storageLocationMismatch`, file-system errors, or
  ///   `CancellationError`.
  package func download(
    _ location: ArtifactLocation, to destination: URL,
    digestAlgorithm: String, checksumAlgorithm: String?
  ) async throws -> ArtifactDownload {
    guard digestAlgorithm == "sha256", checksumAlgorithm == nil || checksumAlgorithm == "sha256"
    else { throw S3Error.unsupportedDigest }
    let response = try await read(.GET, location: location)
    let path = FilePath(destination.path)
    return try await FileSystem.shared.withFileHandle(forWritingAt: path) { file in
      let digest = try await hash(response, writingTo: file)
      return ArtifactDownload(
        location: location, digest: digest.digest, byteCount: digest.byteCount,
        storageChecksum: checksumAlgorithm == nil ? nil : digest.digest
      )
    }
  }

  /// Verifies an assembled multipart object by streaming and hashing its actual bytes.
  ///
  /// Multipart checksums are composite. Verify the actual object bytes without staging a
  /// second copy on disk or loading the object into memory. The object is read at the pinned
  /// version and must match the declared byte count and whole-file SHA-256.
  ///
  /// - Parameters:
  ///   - upload: The expected upload identity to verify against.
  ///   - location: The pinned location of the assembled object.
  /// - Returns: A registration bound to `location` with the observed digest and byte count,
  ///   no storage checksum and no fingerprint.
  /// - Throws: `S3Error.uploadMismatch` when the streamed length or digest differs,
  ///   `.invalidLocation`, `.missingVersion`, `.missingObject`, `.invalidMetadata`,
  ///   `.unavailable`, `ArtifactCatalogError.storageLocationMismatch`, or
  ///   `CancellationError`.
  package func verifyMultipart(
    _ upload: ArtifactUpload, location: ArtifactLocation
  ) async throws -> ArtifactRegistration {
    let response = try await read(.GET, location: location)
    let receipt = try await hash(response, writingTo: nil)
    guard receipt.byteCount == upload.byteCount, receipt.digest.bytes == upload.sha256 else {
      throw S3Error.uploadMismatch
    }
    return ArtifactRegistration(
      blob: .init(location: location, digest: receipt.digest, byteCount: receipt.byteCount),
      originalName: upload.originalName, storageChecksum: nil, fingerprint: nil
    )
  }

  /// Streams a response body into an optional file while computing its SHA-256 digest.
  ///
  /// Writes each chunk at its byte offset and hashes the chunks in order. The returned byte
  /// count is the streamed length; if the response declares `content-length`, the streamed
  /// length must equal it. Cancellation is checked before and after each chunk.
  ///
  /// - Parameters:
  ///   - response: The streaming HTTP response whose body is consumed.
  ///   - file: An optional open file handle to write the body to. Pass `nil` to hash without
  ///     writing.
  /// - Returns: The SHA-256 digest of the streamed bytes and their exact byte count.
  /// - Throws: `S3Error.unavailable` if a chunk is not fully written, `.invalidMetadata` when
  ///   the streamed length disagrees with `content-length`, file-system errors, or
  ///   `CancellationError`.
  private func hash(
    _ response: HTTPClientResponse, writingTo file: (any WritableFileHandleProtocol)?
  ) async throws -> (digest: ArtifactDigest, byteCount: UInt64) {
    var hash = SHA256()
    var offset: Int64 = 0
    for try await chunk in response.body {
      try Task.checkCancellation()
      if let file {
        let written = try await file.write(contentsOf: chunk, toAbsoluteOffset: offset)
        guard written == chunk.readableBytes else { throw S3Error.unavailable }
      }
      chunk.withUnsafeReadableBytes { hash.update(bufferPointer: $0) }
      offset += Int64(chunk.readableBytes)
    }
    try Task.checkCancellation()
    if let length = response.headers.first(name: "content-length"), Int64(length) != offset {
      throw S3Error.invalidMetadata
    }
    let digest = ArtifactDigest(algorithm: "sha256", bytes: Data(hash.finalize()))
    return (digest, UInt64(offset))
  }

  /// Reads a pinned object version, rejecting foreign or unpinned locations.
  ///
  /// The request always includes `versionId`, and HEAD requests enable checksum mode. The
  /// response version header must describe exactly the requested location.
  ///
  /// - Parameters:
  ///   - method: The HTTP method to issue, such as `HEAD` or `GET`.
  ///   - location: The pinned location to read; its storage must equal this connector's
  ///     bucket URL and its revision must be a valid S3 version ID.
  /// - Returns: The provider response for the requested pinned version.
  /// - Throws: `S3Error.invalidLocation` for an unpinned, null or foreign location,
  ///   `.missingVersion` when the response has no usable version header,
  ///   `ArtifactCatalogError.storageLocationMismatch` when the returned version differs from
  ///   the requested one, `.missingObject`, `.invalidMetadata`, `.uploadMismatch` for
  ///   conflicting status codes, `.unavailable`, or `CancellationError`.
  private func read(
    _ method: HTTPMethod, location: ArtifactLocation
  ) async throws -> HTTPClientResponse {
    guard location.storage == bucket.absoluteString,
      case .version(let version) = location.revision, !version.isEmpty, version != "null"
    else { throw S3Error.invalidLocation }
    let response = try await request(
      method, key: location.key, query: [.init(name: "versionId", value: version)])
    guard try self.location(key: location.key, headers: response.headers) == location else {
      throw ArtifactCatalogError.storageLocationMismatch
    }
    return response
  }

  /// Builds a pinned artifact location from an S3 response's version header.
  ///
  /// - Parameters:
  ///   - key: The object key the response describes.
  ///   - headers: The provider response headers containing `x-amz-version-id`.
  /// - Returns: A location in this connector's bucket pinned to the returned version ID.
  /// - Throws: `S3Error.missingVersion` when the header is absent, empty or `"null"`.
  func location(key: String, headers: HTTPHeaders) throws -> ArtifactLocation {
    guard let version = headers.first(name: "x-amz-version-id"), !version.isEmpty,
      version != "null"
    else { throw S3Error.missingVersion }
    return ArtifactLocation(storage: bucket.absoluteString, key: key, revision: .version(version))
  }

  /// Extracts a comparable whole-object SHA-256 checksum from S3 response headers.
  ///
  /// Returns `nil` when the provider supplies no checksum header, reports a checksum type
  /// other than `FULL_OBJECT`, or returns a composite multipart checksum (which contains a
  /// part-count suffix such as `-2`). A missing checksum type is treated as full-object.
  ///
  /// - Parameter headers: The provider response headers to inspect.
  /// - Returns: The decoded 32-byte SHA-256 digest, or `nil` when no comparable checksum is
  ///   available.
  /// - Throws: `S3Error.invalidMetadata` when the checksum value is not valid base64 or does
  ///   not decode to exactly 32 bytes.
  private func checksum(_ headers: HTTPHeaders) throws -> ArtifactDigest? {
    guard let encoded = headers.first(name: "x-amz-checksum-sha256"),
      headers.first(name: "x-amz-checksum-type").map({ $0 == "FULL_OBJECT" }) != false,
      !encoded.contains("-")
    else { return nil }
    guard let data = Data(base64Encoded: encoded), data.count == SHA256.byteCount else {
      throw S3Error.invalidMetadata
    }
    return ArtifactDigest(algorithm: "sha256", bytes: data)
  }

  /// Returns the canonical S3 key for an artifact registration.
  ///
  /// The key is `artifacts/<lowercased UUID>`.
  ///
  /// - Parameter id: The artifact identifier.
  /// - Returns: The object key under the `artifacts/` prefix.
  func objectKey(_ id: ArtifactID) -> String {
    "artifacts/\(id.rawValue.uuidString.lowercased())"
  }

  /// Builds an object URL from this connector's bucket URL for signing.
  ///
  /// Appends the key to the bucket path, sets any query items and passes the URL through
  /// the signer's URL processor. Rejects empty keys and keys containing `.` or `..` path
  /// components.
  ///
  /// - Parameters:
  ///   - key: The object key relative to the bucket URL.
  ///   - query: Optional query items to append to the URL.
  /// - Returns: The processed object URL.
  /// - Throws: `S3Error.invalidLocation` when the key is empty or contains traversal
  ///   segments, or when the bucket or resulting URL cannot be formed.
  func objectURL(key: String, query: [URLQueryItem] = []) throws -> URL {
    guard !key.isEmpty, !key.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
      var parts = URLComponents(url: bucket, resolvingAgainstBaseURL: false)
    else { throw S3Error.invalidLocation }
    parts.path += "/" + key
    if !query.isEmpty { parts.queryItems = query }
    guard let url = parts.url, let encoded = signer.processURL(url: url) else {
      throw S3Error.invalidLocation
    }
    return encoded
  }

  /// Sends a signed S3 request and maps provider status codes to connector errors.
  ///
  /// HEAD requests enable checksum mode. When a body is supplied, the request includes
  /// `If-None-Match: *` and is signed with the body digest; PUT bodies use JSON metadata
  /// headers and other bodies use `application/xml`. Every request is SigV4-signed before
  /// execution. Responses with status 200 are returned, as are 204 responses to DELETE.
  /// Other statuses map to `S3Error.missingObject` (404), `S3Error.uploadMismatch` (409 or
  /// 412) or `S3Error.unavailable` (anything else).
  ///
  /// - Parameters:
  ///   - method: The HTTP method to send.
  ///   - key: The object key relative to the bucket URL.
  ///   - query: Optional query items, such as `versionId` or multipart parameters.
  ///   - body: An optional request body. PUT bodies are treated as JSON.
  /// - Returns: The accepted provider response with its body unread.
  /// - Throws: `S3Error.invalidLocation` for an invalid key or URL, `.missingObject` for 404,
  ///   `.uploadMismatch` for 409 or 412, `.unavailable` for transport failures or other
  ///   statuses, or `CancellationError` when the task is cancelled.
  func request(
    _ method: HTTPMethod, key: String, query: [URLQueryItem] = [], body: Data? = nil
  ) async throws -> HTTPClientResponse {
    let url = try objectURL(key: key, query: query)
    var request = HTTPClientRequest(url: url.absoluteString)
    request.method = method
    var headers = HTTPHeaders()
    if method == .HEAD { headers.add(name: "x-amz-checksum-mode", value: "ENABLED") }
    if let body {
      request.body = .bytes(body)
      if method == .PUT {
        headers.add(name: "content-type", value: "application/json")
        headers.add(name: "x-amz-sdk-checksum-algorithm", value: "SHA256")
        headers.add(
          name: "x-amz-checksum-sha256", value: Data(SHA256.hash(data: body)).base64EncodedString())
      } else {
        headers.add(name: "content-type", value: "application/xml")
      }
      headers.add(name: "if-none-match", value: "*")
    }
    request.headers = signer.signHeaders(
      url: url, method: method, headers: headers, body: body.map { .data($0) }
    )
    let response: HTTPClientResponse
    do {
      response = try await execute(request)
    } catch {
      try Task.checkCancellation()
      throw S3Error.unavailable
    }
    switch response.status {
    case .ok: return response
    case .noContent where method == .DELETE: return response
    case .notFound: throw S3Error.missingObject
    case .conflict, .preconditionFailed: throw S3Error.uploadMismatch
    default: throw S3Error.unavailable
    }
  }
}

/// Publishes and cleans up immutable fingerprint reference files in S3.
///
/// Fingerprint files live under the `fingerprints/` prefix, keyed by job ID, so cancellation
/// and retry cleanup only touch the job's own object version.
extension S3ArtifactStorage: FingerprintPublisher {
  /// Returns the S3 key for a job's fingerprint reference file.
  ///
  /// The key is `fingerprints/<lowercased UUID>.json`.
  ///
  /// - Parameter job: The fingerprint job identifier.
  /// - Returns: The object key under the `fingerprints/` prefix.
  private func fingerprintKey(_ job: FingerprintJobID) -> String {
    "fingerprints/\(job.rawValue.uuidString.lowercased()).json"
  }

  /// Deletes the fingerprint reference published for a cancelled generation.
  ///
  /// A cancelled generation may have reached S3 before the PUT was interrupted. Only its
  /// job-specific key is eligible, and only the observed version is removed. A missing
  /// object is treated as already absent.
  ///
  /// - Parameter job: The cancelled job whose fingerprint object is removed.
  /// - Throws: `S3Error.missingVersion` when the object has no pinned version,
  ///   `.invalidLocation` for an invalid key, or transport or provider errors from HEAD or
  ///   DELETE. Missing objects are ignored.
  func discardFingerprint(job: FingerprintJobID) async throws {
    let key = fingerprintKey(job)
    do {
      let headers = try await request(.HEAD, key: key).headers
      let pinned = try location(key: key, headers: headers)
      guard case .version(let version) = pinned.revision else { throw S3Error.missingVersion }
      _ = try await request(.DELETE, key: key, query: [.init(name: "versionId", value: version)])
    } catch S3Error.missingObject {
      return
    }
  }

  /// Publishes a job's immutable fingerprint reference file under a conditional PUT.
  ///
  /// A retry after a lost PUT response may reuse only the identical reference. The
  /// conditional write also prevents a stale worker from overwriting it. The PUT carries
  /// `If-None-Match: *`; if the object already exists, the existing version must have the
  /// same SHA-256 digest and byte count.
  ///
  /// - Parameters:
  ///   - bytes: The encoded fingerprint reference file content.
  ///   - job: The job identifier used to namespace the object key.
  /// - Returns: The pinned blob for the stored reference, with its SHA-256 digest and byte
  ///   count.
  /// - Throws: `S3Error.uploadMismatch` when the existing object differs from `bytes` or the
  ///   conditional PUT is rejected, `.invalidMetadata` when no usable checksum is returned
  ///   or read, `.invalidLocation`, `.missingVersion`, `.missingObject`, `.unavailable`, or
  ///   `CancellationError`.
  package func publishFingerprint(
    _ bytes: Data, job: FingerprintJobID
  ) async throws -> ArtifactBlob {
    let key = fingerprintKey(job)
    let digest = ArtifactDigest(algorithm: "sha256", bytes: Data(SHA256.hash(data: bytes)))
    let pinned: ArtifactLocation
    do {
      let response = try await request(.PUT, key: key, body: bytes)
      let written = try location(key: key, headers: response.headers)
      var observed = try checksum(response.headers)
      if observed == nil {
        observed = try await metadata(for: written).checksum
      }
      guard observed == digest else { throw S3Error.invalidMetadata }
      pinned = written
    } catch S3Error.uploadMismatch {
      let headers = try await request(.HEAD, key: key).headers
      pinned = try location(key: key, headers: headers)
      guard try checksum(headers) == digest,
        headers.first(name: "content-length").flatMap(UInt64.init) == UInt64(bytes.count)
      else { throw S3Error.uploadMismatch }
    }
    return ArtifactBlob(location: pinned, digest: digest, byteCount: UInt64(bytes.count))
  }
}
