import AsyncHTTPClient
import Crypto
import Foundation
import GRDB
import HummingbirdTesting
import Testing

@testable import ViinoviAdapters
@testable import ViinoviCore
@testable import ViinoviServer

private let credentials = [
  "AWS_ACCESS_KEY_ID": "test-access",
  "AWS_SECRET_ACCESS_KEY": "test-secret",
  "AWS_SESSION_TOKEN": "temporary-token",
]
private let payload = Data("sample".utf8)
private let sha256 = Data(SHA256.hash(data: payload))
private let upload = ArtifactUpload(sha256: sha256, byteCount: 6, originalName: "sample.txt")
private let version = "version+/=1"

private func storage(
  pathStyle: Bool = true, execute: @escaping S3ArtifactStorage.Execute
) throws -> S3ArtifactStorage {
  try S3ArtifactStorage(
    configuration: .init(
      endpoint: "https://objects.example.org:9000", bucket: "research", region: "us-east-1",
      pathStyle: pathStyle, uploadTTLSeconds: 300, catalogPath: "catalog.sqlite"
    ), environment: credentials, execute: execute
  )
}

private func head(
  checksum: String = sha256.base64EncodedString(), size: String = "6",
  versionID: String = version
) -> HTTPClientResponse {
  HTTPClientResponse(headers: [
    "x-amz-version-id": versionID, "x-amz-checksum-sha256": checksum, "content-length": size,
  ])
}

@Suite("S3 deduplication")
struct S3DeduplicationTests {
  @Test func reuseIsScopedToVerifiedUploadsInOneBucket() async throws {
    let repository = try SQLiteArtifactRepository(path: ":memory:")
    let backend = try storage { _ in head() }
    let uploads = ArtifactUploads(storage: backend, repository: repository)
    let legacy = try await backend.confirm(upload, id: ArtifactID())
    _ = try await repository.register(legacy)
    let id = ArtifactID(try await uploads.begin(upload).uploadID)
    _ = try await uploads.complete(id)
    #expect(try await repository.inspect(id).handle.blob != legacy.blob)
    let other = try storage(pathStyle: false) { _ in throw S3Error.unavailable }
    let isolated = ArtifactUploads(storage: other, repository: repository)
    guard case .single = try await isolated.begin(upload) else { throw TestFailure.unavailable }
    let unavailable = ArtifactUploads(
      storage: try storage { _ in throw S3Error.unavailable }, repository: repository)
    await #expect(throws: S3Error.unavailable) { try await unavailable.begin(upload) }
    let hit = try await uploads.begin(upload)
    let original = try await repository.inspect(id)
    #expect(
      try await repository.inspect(ArtifactID(hit.uploadID)).handle.blob == original.handle.blob)
  }

  @Test func concurrentImportsRetryCleanupAfterRestart() async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("catalog.sqlite").path
    let backend = try storage { request in
      if request.method == .DELETE { return HTTPClientResponse(status: .serviceUnavailable) }
      #expect(request.method == .HEAD)
      return head()
    }
    let left = ArtifactUploads(
      storage: backend, repository: try SQLiteArtifactRepository(path: path))
    let right = ArtifactUploads(
      storage: backend, repository: try SQLiteArtifactRepository(path: path))
    let one = ArtifactID(try await left.begin(upload).uploadID)
    let two = ArtifactID(try await right.begin(upload).uploadID)
    async let first = left.complete(one)
    async let second = right.complete(two)
    let ids = try await (first, second)
    #expect(ids.0 == one && ids.1 == two)
    let record = try await left.repository.inspect(one)
    #expect(try await right.repository.inspect(two).handle.blob == record.handle.blob)
    let winner = record.handle.blob.location
    let loser = winner.key == backend.objectKey(one) ? two : one
    let redundant = ArtifactLocation(
      storage: winner.storage, key: backend.objectKey(loser), revision: .version(version))
    try await left.cleanRedundantVersions()
    let reopened = try SQLiteArtifactRepository(path: path)
    #expect(try await reopened.redundantVersions(storage: winner.storage) == [redundant])
    let retry = ArtifactUploads(
      storage: try storage { request in
        #expect(request.method == .DELETE)
        #expect(request.url.contains("/" + redundant.key + "?versionId=version%2B%2F%3D1"))
        return HTTPClientResponse(status: .noContent)
      }, repository: reopened)
    #expect(try await retry.complete(one) == one)
    #expect(try await retry.complete(two) == two)
    try await retry.cleanRedundantVersions()
    #expect(try await reopened.redundantVersions(storage: winner.storage).isEmpty)
  }

  @Test func missingOrDamagedVersionsCannotBeReused() async throws {
    let repository = try SQLiteArtifactRepository(path: ":memory:")
    let valid = ArtifactUploads(storage: try storage { _ in head() }, repository: repository)
    let wrongSize = ArtifactUpload(sha256: sha256, byteCount: 7, originalName: nil)
    for response in ["missing", "size", "digest"] {
      let id = ArtifactID(try await valid.begin(upload).uploadID)
      _ = try await valid.complete(id)
      await #expect(throws: S3Error.uploadMismatch) { try await valid.begin(wrongSize) }
      let invalid = ArtifactUploads(
        storage: try storage { request in
          #expect(request.url.contains("versionId=version%2B%2F%3D1"))
          switch response {
          case "missing": return HTTPClientResponse(status: .notFound)
          case "size": return head(size: "7")
          default: return head(checksum: Data(repeating: 0, count: 32).base64EncodedString())
          }
        }, repository: repository)
      guard case .single = try await invalid.begin(upload) else {
        Issue.record("Expected a fresh upload")
        return
      }
      #expect(
        try await repository.canonical(upload, storage: valid.storage.namespace) == nil)
    }
  }

  @Test func quarantineScopesEvidenceToTheAffectedVersion() async throws {
    let repository = try SQLiteArtifactRepository(path: ":memory:")
    let uploads = ArtifactUploads(storage: try storage { _ in head() }, repository: repository)
    let id = ArtifactID(try await uploads.begin(upload).uploadID)
    _ = try await uploads.complete(id)
    let alias = ArtifactID(try await uploads.begin(upload).uploadID)
    try await repository.invalidate(
      id, reason: .fingerprintMismatch(job: FingerprintJobID(), detail: "different root"))
    #expect(try await repository.inspect(alias).integrity == .unverified)
    let third = ArtifactID(try await uploads.begin(upload).uploadID)
    let mismatch = ChecksumVerification.mismatched(expected: upload.digest, actual: digest(content))
    _ = try await repository.recordChecksum(mismatch, for: alias, request: nil)
    #expect(try await repository.inspect(third).integrity.isInvalidated)
    guard case .single = try await uploads.begin(upload) else { throw TestFailure.unavailable }
  }
}

@Suite("S3 artifact storage")
struct S3ArtifactStorageTests {
  @Test func migratesVersionOneWithoutChangingRegistrations() async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("catalog.sqlite").path
    let initial = try SQLiteArtifactRepository(path: path)
    let id = try await initial.register(registration())
    let record = try await initial.inspect(id)
    try await initial.queue.write { database in
      try database.execute(
        sql: """
          DROP TABLE run_events;
          DROP TABLE asset_usage;
          DROP TABLE dependencies;
          DROP TABLE job_runs;
          DROP TABLE runs;
          DROP TABLE jobs;
          DROP TABLE workflows;
          DROP TABLE asset_links;
          DROP TABLE asset_owners;
          DROP TABLE artifact_uploads;
          DROP TABLE verified_blobs;
          DROP TABLE redundant_versions;
          DROP INDEX artifacts_location;
          ALTER TABLE artifacts DROP COLUMN location;
          PRAGMA user_version = 1;
          """)
    }
    let migrated = try SQLiteArtifactRepository(path: path)
    #expect(try await migrated.inspect(id) == record)
    let uploads = ArtifactUploads(storage: try storage { _ in head() }, repository: migrated)
    await #expect(throws: UploadError.unknownUpload) { try await uploads.complete(id) }
    let grant = try await uploads.begin(upload)
    #expect(try await uploads.complete(ArtifactID(grant.uploadID)) == ArtifactID(grant.uploadID))
  }

  @Test func interruptedDownloadLeavesNoPartialFile() async throws {
    let backend = try storage { _ in
      var response = head()
      response.body = .stream(
        AsyncThrowingStream { continuation in
          continuation.yield(.init(string: "sam"))
          continuation.finish(throwing: TestFailure.unavailable)
        })
      return response
    }
    let location = ArtifactLocation(
      storage: "https://objects.example.org:9000/research", key: "data", revision: .version(version)
    )
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("payload")
    await #expect(throws: TestFailure.unavailable) {
      try await backend.download(
        location, to: file, digestAlgorithm: "sha256", checksumAlgorithm: nil)
    }
    #expect(!FileManager.default.fileExists(atPath: file.path))
  }

  @Test func signedURLBindsHeadersAndSupportsVirtualHosting() throws {
    let backend = try storage(pathStyle: false) { _ in throw S3Error.unavailable }
    let signed = try backend.presign(upload, id: ArtifactID())
    #expect(signed.url.host == "research.objects.example.org")
    #expect(signed.url.port == 9000)
    #expect(signed.headers["x-amz-checksum-sha256"] == sha256.base64EncodedString())
    #expect(signed.headers["if-none-match"] == "*")
    #expect(signed.headers["x-amz-sdk-checksum-algorithm"] == "SHA256")
    let url = try #require(URLComponents(url: signed.url, resolvingAgainstBaseURL: false))
    let query = try #require(url.queryItems)
    #expect(query.contains(.init(name: "X-Amz-Expires", value: "300")))
    #expect(query.contains(.init(name: "X-Amz-Security-Token", value: "temporary-token")))
    let expected = "host;if-none-match;x-amz-checksum-sha256;x-amz-sdk-checksum-algorithm"
    #expect(query.contains(.init(name: "X-Amz-SignedHeaders", value: expected)))
    #expect(query.contains { $0.name == "X-Amz-Signature" && $0.value?.count == 64 })
    #expect(!signed.url.absoluteString.contains("test-secret"))
  }

  @Test func completionRequiresMatchingChecksumSizeAndVersion() async throws {
    let id = ArtifactID()
    let invalid = try storage { _ in
      head(checksum: Data(repeating: 0, count: 32).base64EncodedString())
    }
    await #expect(throws: S3Error.uploadMismatch) { try await invalid.confirm(upload, id: id) }
    let wrongSize = try storage { _ in head(size: "7") }
    await #expect(throws: S3Error.uploadMismatch) { try await wrongSize.confirm(upload, id: id) }
    let unversioned = try storage { _ in head(versionID: "null") }
    await #expect(throws: S3Error.missingVersion) { try await unversioned.confirm(upload, id: id) }
    let malformed = try storage { _ in head(checksum: "invalid") }
    await #expect(throws: S3Error.invalidMetadata) { try await malformed.confirm(upload, id: id) }
    let composite = try storage { _ in head(checksum: sha256.base64EncodedString() + "-2") }
    await #expect(throws: S3Error.uploadMismatch) { try await composite.confirm(upload, id: id) }
  }

  @Test func readsPinnedVersionAndHashesActualBytes() async throws {
    let backend = try storage { request in
      #expect(request.url.contains("versionId=version%2B%2F%3D1"))
      #expect(request.headers.first(name: "authorization")?.hasPrefix("AWS4-HMAC-SHA256") == true)
      if request.method == .HEAD {
        #expect(request.headers.first(name: "x-amz-checksum-mode") == "ENABLED")
        return head()
      }
      #expect(request.method == .GET)
      var response = head(size: "7")
      response.body = .stream(
        AsyncStream { continuation in
          continuation.yield(.init(string: "sam"))
          continuation.yield(.init(string: "ple!"))
          continuation.finish()
        })
      return response
    }
    let location = ArtifactLocation(
      storage: "https://objects.example.org:9000/research", key: "objects/data +1",
      revision: .version(version)
    )
    let metadata = try await backend.metadata(for: location)
    #expect(metadata.checksum?.bytes == sha256)
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("payload")
    let receipt = try await backend.download(
      location, to: file, digestAlgorithm: "sha256", checksumAlgorithm: "sha256"
    )
    let bytes = try Data(contentsOf: file)
    #expect(bytes == Data("sample!".utf8))
    #expect(receipt.digest.bytes == Data(SHA256.hash(data: bytes)))
    #expect(receipt.storageChecksum == receipt.digest)
    #expect(receipt.byteCount == 7)
    #expect(receipt.digest != metadata.checksum)
    await #expect(throws: (any Error).self) {
      try await backend.download(
        location, to: file, digestAlgorithm: "sha256", checksumAlgorithm: nil)
    }
    #expect(try Data(contentsOf: file) == bytes)
  }

  @Test func rejectsWrongVersionAndUnpinnedReads() async throws {
    let backend = try storage { _ in head(versionID: "other") }
    let location = ArtifactLocation(
      storage: "https://objects.example.org:9000/research", key: "data", revision: .version(version)
    )
    await #expect(throws: ArtifactCatalogError.storageLocationMismatch) {
      try await backend.metadata(for: location)
    }
    let unpinned = ArtifactLocation(
      storage: location.storage, key: location.key, revision: .immutableKey)
    await #expect(throws: S3Error.invalidLocation) { try await backend.metadata(for: unpinned) }
    let external = ArtifactLocation(
      storage: "other", key: location.key, revision: location.revision)
    await #expect(throws: S3Error.invalidLocation) { try await backend.metadata(for: external) }
  }

  @Test func concurrentCompletionRegistersOnceAfterRestart() async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("catalog.sqlite").path
    let backend = try storage { _ in head() }
    let first = ArtifactUploads(
      storage: backend, repository: try SQLiteArtifactRepository(path: path))
    let grant = try await first.begin(upload)
    let id = ArtifactID(grant.uploadID)
    let second = ArtifactUploads(
      storage: backend, repository: try SQLiteArtifactRepository(path: path))
    async let left = first.complete(id)
    async let right = second.complete(id)
    let (one, two) = try await (left, right)
    #expect(one == id && two == id)
    let record = try await first.repository.inspect(id)
    #expect(record.handle.blob.location.revision == .version(version))
    #expect(record.registration.originalName == upload.originalName)
    #expect(record.registration.storageChecksum?.bytes == sha256)
    #expect(try await second.repository.lookup(digest: record.handle.blob.digest) == [id])
  }
}

func s3TestDirectory() throws -> URL {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
  return directory
}

func s3TestEnvironment(in directory: URL) throws -> [String: String] {
  let schema = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Config/ServerConfig.pkl")
  let config = directory.appendingPathComponent("server.pkl")
  let module = """
    amends "\(schema.path)"
    identity = new Identity {
      issuer = "https://issuer.example"
      audience = "viinovi"
      algorithms = new { "ES256" }
      legacySubject = "alice"
    }
    storage = new S3Storage {
      endpoint = "http://127.0.0.1:9000"
      bucket = "research"
      catalogPath = "\(directory.path)/catalog.sqlite"
      uploadTTLSeconds = 120
    }
    """
  try module.write(to: config, atomically: true, encoding: .utf8)
  var environment = credentials
  environment["VIINOVI_CONFIG"] = config.path
  return environment
}

@Suite("Direct upload routes")
struct ArtifactUploadRouteTests {
  @Test func disabledByDefaultAndRequiresCredentials() async throws {
    let app = try await makeApplication(environment: [:])
    try await app.test(.router) { client in
      let response = try await client.execute(
        uri: "/artifacts/uploads", method: .post, headers: try await TestIdentity.headers())
      #expect(response.status == .notFound)
    }
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    var settings = try s3TestEnvironment(in: directory)
    settings["AWS_SECRET_ACCESS_KEY"] = nil
    await #expect(throws: S3Error.missingCredentials) {
      try await makeApplication(environment: settings)
    }
  }

  @Test func issuesGrantAndConfirmsOnlyAfterSuccessfulHead() async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = try s3TestEnvironment(in: directory)
    let app = try await makeApplication(
      environment: settings, identityFetch: TestIdentity.fetch
    ) { request in
      #expect(request.method == .HEAD)
      return HTTPClientResponse(status: .notFound)
    }
    let signed = try await app.test(.router) { client in
      let response = try await client.execute(
        uri: "/artifacts/uploads", method: .post, headers: try await TestIdentity.headers(),
        body: .init(bytes: try JSONEncoder().encode(upload))
      )
      #expect(response.status == .created)
      #expect(response.headers[.cacheControl] == "no-store")
      let grant = try JSONDecoder().decode(
        SignedUpload.self, from: Data(response.body.readableBytesView))
      #expect(grant.expiresInSeconds == 120)
      #expect(grant.url.path == "/research/artifacts/\(grant.uploadID.uuidString.lowercased())")
      let uri = "/artifacts/uploads/\(grant.uploadID)/complete"
      let pending = try await client.execute(
        uri: uri, method: .post, headers: try await TestIdentity.headers())
      #expect(pending.status == .conflict)
      return grant
    }
    let reopened = try await makeApplication(
      environment: settings, identityFetch: TestIdentity.fetch
    ) { _ in head() }
    try await reopened.test(.router) { client in
      let uri = "/artifacts/uploads/\(signed.uploadID)/complete"
      let completed = try await client.execute(
        uri: uri, method: .post, headers: try await TestIdentity.headers())
      #expect(completed.status == .ok)
      let retry = try await client.execute(
        uri: uri, method: .post, headers: try await TestIdentity.headers())
      #expect(retry.body == completed.body)
      let unknown = try await client.execute(
        uri: "/artifacts/uploads/\(UUID())/complete", method: .post,
        headers: try await TestIdentity.headers())
      #expect(unknown.status == .notFound)
      let bad = try await client.execute(
        uri: "/artifacts/uploads", method: .post, headers: try await TestIdentity.headers(),
        body: .init(string: #"{"sha256":"AA==","byteCount":2}"#)
      )
      #expect(bad.status == .badRequest)
    }
  }
}
