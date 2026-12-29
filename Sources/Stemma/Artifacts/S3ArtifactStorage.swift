import AsyncHTTPClient
import Crypto
import Foundation
import NIOHTTP1
import SotoSignerV4

import _NIOFileSystem

/// S3 objects are pinned by version ID. A key alone can change after a signed PUT.
struct S3ArtifactStorage: ArtifactStorage {
  typealias Execute = @Sendable (HTTPClientRequest) async throws -> HTTPClientResponse

  let bucket: URL
  let signer: AWSSigner
  let ttl: Int
  private let execute: Execute

  init(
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

  func presign(_ upload: ArtifactUpload, id: ArtifactID) throws -> SignedUpload {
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
  func putFile(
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

  /// Only completion may look up the latest version. Persist the version returned
  /// by the same HEAD that supplied the checksum and size.
  func confirm(_ upload: ArtifactUpload, id: ArtifactID) async throws -> ArtifactRegistration {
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

  func metadata(for location: ArtifactLocation) async throws -> ArtifactStorageMetadata {
    let response = try await read(.HEAD, location: location)
    return ArtifactStorageMetadata(location: location, checksum: try checksum(response.headers))
  }

  /// A pinned multipart version already passed a full streaming SHA-256 check.
  /// Its composite provider checksum cannot be compared to the byte digest.
  func matches(_ blob: ArtifactBlob) async throws -> Bool {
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

  func deleteRedundant(_ location: ArtifactLocation) async throws {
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

  func download(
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

  /// Multipart checksums are composite. Verify the actual object bytes without
  /// staging a second copy on disk or loading the object into memory.
  func verifyMultipart(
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

  func location(key: String, headers: HTTPHeaders) throws -> ArtifactLocation {
    guard let version = headers.first(name: "x-amz-version-id"), !version.isEmpty,
      version != "null"
    else { throw S3Error.missingVersion }
    return ArtifactLocation(storage: bucket.absoluteString, key: key, revision: .version(version))
  }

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

  func objectKey(_ id: ArtifactID) -> String {
    "artifacts/\(id.rawValue.uuidString.lowercased())"
  }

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

extension S3ArtifactStorage: FingerprintPublisher {
  private func fingerprintKey(_ job: FingerprintJobID) -> String {
    "fingerprints/\(job.rawValue.uuidString.lowercased()).json"
  }

  /// A cancelled generation may have reached S3 before the PUT was interrupted.
  /// Only its job-specific key is eligible, and only the observed version is removed.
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

  /// A retry after a lost PUT response may reuse only the identical reference.
  /// The conditional write also prevents a stale worker from overwriting it.
  func publishFingerprint(_ bytes: Data, job: FingerprintJobID) async throws -> ArtifactBlob {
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
