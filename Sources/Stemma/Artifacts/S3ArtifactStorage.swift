import AsyncHTTPClient
import Crypto
import Foundation
import NIOFileSystem
import NIOHTTP1
import SotoSignerV4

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
      headers.add(name: "content-type", value: "application/xml")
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
