import Crypto
import Foundation
import HummingbirdTesting
import Testing

@testable import ViinoviAdapters
@testable import ViinoviCore
@testable import ViinoviServer

@Suite("FASTA catalog acceptance")
struct FASTAAcceptanceTests {
  private let original = Data(">a\nACGT\n>b\nTT\n".utf8)
  private let reordered = Data(">b\nTT\n>a\nACGT\n".utf8)

  @Test(arguments: ["structural", "order-independent"])
  func orderingAndRenaming(mode: String) async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = try s3TestEnvironment(in: directory)
    let bucket = FingerprintBucket(objects: [:])
    let app = try await makeApplication(
      environment: settings, identityFetch: TestIdentity.fetch, execute: bucket.execute)
    let (first, second) = try await app.test(.router) { client in
      let first = try await upload(original, name: "reads.fa", client: client, bucket: bucket)
      let second = try await upload(reordered, name: "reordered.fa", client: client, bucket: bucket)
      return (first, second)
    }

    let restarted = try await makeApplication(
      environment: settings, identityFetch: TestIdentity.fetch, execute: bucket.execute)
    let (alias, roots) = try await restarted.test(.router) { client in
      let renamed = try await start(original, name: "renamed.fasta", client: client)
      let hit = try JSONDecoder().decode(ReusedUpload.self, from: renamed)
      #expect(hit.reused)
      let fields = try #require(JSONSerialization.jsonObject(with: renamed) as? [String: Any])
      #expect(fields["url"] == nil && fields["uploadID"] == nil)
      let alias = ArtifactID(hit.artifactID)
      var roots: [Data] = []
      for id in [first, second, alias] {
        roots.append(try await generateAndVerify(id, mode: mode, client: client, bucket: bucket))
      }
      return (alias, roots)
    }
    #expect(Set([first, second, alias]).count == 3)
    #expect(roots[0] == roots[2])
    #expect((roots[0] == roots[1]) == (mode == "order-independent"))
    let keys = await bucket.objects.keys.filter { $0.hasPrefix("artifacts/") }
    #expect(keys.count == 2)
    try await checkCatalog(settings, bucket: bucket, first: first, second: second, alias: alias)
    try await checkLinks(
      settings: settings, first: first, second: second, mode: mode, bucket: bucket)
  }

  private func checkLinks(
    settings: [String: String], first: ArtifactID, second: ArtifactID, mode: String,
    bucket: FingerprintBucket
  ) async throws {
    let restarted = try await makeApplication(
      environment: settings, identityFetch: TestIdentity.fetch, execute: bucket.execute)
    let config = try #require(try await ServerConfiguration.load(environment: settings).storage)
    let owner = try SQLiteArtifactRepository(
      path: config.catalogPath, legacyOwner: TestIdentity.owner)
    let deadline = try await owner.scheduleDeletion(
      first, grace: 1, now: Date(timeIntervalSince1970: 0))
    try await owner.expireAssets(now: deadline)
    try await restarted.test(.router) { client in
      let path = "/artifacts/\(second.rawValue)"
      let headers = try await TestIdentity.headers()
      let candidates = try await client.execute(
        uri: path + "/matches", method: .get, headers: headers)
      #expect(candidates.status == .ok)
      let matches = String(buffer: candidates.body)
      #expect(matches.contains(first.rawValue.uuidString) == (mode == "order-independent"))
      #expect(try await owner.asset(first).replacement == nil)
      let link = try await client.execute(
        uri: path + "/links", method: .post, headers: headers,
        body: .init(bytes: try JSONEncoder().encode(["historicalID": first.rawValue])))
      if mode == "order-independent" {
        #expect(link.status == .noContent)
        #expect(try await owner.asset(first).replacement == second.rawValue)
      } else {
        #expect(link.status == .conflict)
      }
      let returning = try await start(original, name: "returned.fa", client: client)
      let hit = try JSONDecoder().decode(ReusedUpload.self, from: returning)
      #expect(try await owner.asset(first).replacement == hit.artifactID)
    }
  }

  private func start(
    _ bytes: Data, name: String, client: some TestClientProtocol
  ) async throws -> Data {
    let request = ArtifactUpload(
      sha256: Data(SHA256.hash(data: bytes)), byteCount: UInt64(bytes.count), originalName: name)
    let response = try await client.execute(
      uri: "/artifacts/uploads", method: .post, headers: try await TestIdentity.headers(),
      body: .init(bytes: JSONEncoder().encode(request)))
    #expect(response.status == .created)
    return Data(response.body.readableBytesView)
  }

  private func upload(
    _ bytes: Data, name: String, client: some TestClientProtocol, bucket: FingerprintBucket
  ) async throws -> ArtifactID {
    let response = try await start(bytes, name: name, client: client)
    let grant = try JSONDecoder().decode(SignedUpload.self, from: response)
    let checksum = Data(SHA256.hash(data: bytes)).base64EncodedString()
    #expect(grant.headers["x-amz-checksum-sha256"] == checksum)
    #expect(grant.url.path == "/research/artifacts/\(grant.uploadID.uuidString.lowercased())")
    await bucket.replace(String(grant.url.path.dropFirst("/research/".count)), with: bytes)
    let completion = try await client.execute(
      uri: "/artifacts/uploads/\(grant.uploadID)/complete", method: .post,
      headers: try await TestIdentity.headers())
    #expect(completion.status == .ok)
    let result = try JSONDecoder().decode(
      Completion.self, from: Data(completion.body.readableBytesView))
    return ArtifactID(result.artifactID)
  }

  private struct Completion: Decodable {
    let artifactID: UUID
  }

  private func generateAndVerify(
    _ id: ArtifactID, mode: String, client: some TestClientProtocol, bucket: FingerprintBucket
  ) async throws -> Data {
    let path = "/artifacts/\(id.rawValue)"
    let request = try JSONEncoder().encode(["format": "fasta", "mode": mode])
    let generated = try await client.execute(
      uri: path + "/fingerprints", method: .post, headers: try await TestIdentity.headers(),
      body: .init(bytes: request))
    #expect(generated.status == .accepted)
    let creation = try JSONDecoder().decode(
      JobResponse.self, from: Data(generated.body.readableBytesView))
    let result = try await waitForJob(client, id: creation.jobID)
    #expect(result.status == "generated")
    let reference = try #require(result.reference)
    let saved = try #require(await bucket.objects[reference.blob.location.key])
    let file = try JSONDecoder().decode(StructuralFingerprintFile.self, from: saved)
    #expect(file.profile.algorithm == mode)
    #expect(file.artifactDigest == reference.artifactDigest)
    let verification = try await client.execute(
      uri: path + "/verify", method: .post, headers: try await TestIdentity.headers())
    #expect(verification.status == .accepted)
    let job = try JSONDecoder().decode(
      JobResponse.self, from: Data(verification.body.readableBytesView))
    #expect(try await waitForJob(client, id: job.jobID).status == "matched")
    return file.rootDigest
  }

  private func checkCatalog(
    _ settings: [String: String], bucket: FingerprintBucket,
    first: ArtifactID, second: ArtifactID, alias: ArtifactID
  ) async throws {
    let config = try #require(try await ServerConfiguration.load(environment: settings).storage)
    let repository = try SQLiteArtifactRepository(path: config.catalogPath)
    let storage = try S3ArtifactStorage(
      configuration: config, environment: settings, execute: bucket.execute)
    let catalog = ArtifactCatalog(
      repository: repository, storage: storage, dispatcher: RecordingDispatcher())
    let originalBlob = try await catalog.resolve(first).blob
    let reorderedBlob = try await catalog.resolve(second).blob
    #expect(try await catalog.resolve(alias).blob == originalBlob)
    #expect(originalBlob.location != reorderedBlob.location)
    #expect(originalBlob.digest != reorderedBlob.digest)
    #expect(try await repository.lookup(digest: originalBlob.digest) == [first, alias])
    #expect(try await repository.lookup(digest: reorderedBlob.digest) == [second])
    var references = Set<ArtifactLocation>()
    for (id, name, bytes) in [
      (first, "reads.fa", original), (second, "reordered.fa", reordered),
      (alias, "renamed.fasta", original),
    ] {
      let record = try await catalog.inspect(id)
      #expect(record.registration.originalName == name)
      #expect(
        record.handle.blob.digest == digest(Data(SHA256.hash(data: bytes)), algorithm: "sha256"))
      #expect(record.handle.blob.byteCount == UInt64(bytes.count))
      let reference = try #require(record.fingerprint)
      #expect(reference.artifactDigest == record.handle.blob.digest)
      references.insert(reference.blob.location)
      let staged = try await catalog.fetch(id)
      defer { try? staged.discard() }
      #expect(try Data(contentsOf: staged.fileURL) == bytes)
    }
    #expect(references.count == 3)
  }
}
