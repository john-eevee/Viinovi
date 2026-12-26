import AsyncHTTPClient
import Crypto
import Foundation
import HummingbirdTesting
import Testing

@testable import Stemma

private let jsonBytes = Data(#"{"a":1,"b":[2,3]}"#.utf8)
private let jsonProfile = FingerprintProfile(
  format: "json", algorithm: "structural", schemaVersion: 1)
private let jsonDigest = ArtifactDigest(
  algorithm: "sha256", bytes: Data(SHA256.hash(data: jsonBytes)))
private let source = ArtifactLocation(
  storage: "http://127.0.0.1:9000/research", key: "artifacts/input", revision: .version("source")
)

private actor FingerprintBucket {
  var objects: [String: Data] = ["artifacts/input": jsonBytes]
  var writes = 0
  var reads: [String] = []
  var cancelledPUT = false
  let pauseFirstWrite: Bool

  init(pauseFirstWrite: Bool = false) {
    self.pauseFirstWrite = pauseFirstWrite
  }

  func execute(_ request: HTTPClientRequest) async throws -> HTTPClientResponse {
    let url = try #require(URLComponents(string: request.url))
    let key = String(url.path.dropFirst("/research/".count))
    let revision = key.hasPrefix("artifacts/") ? "source" : "reference"
    #expect(request.headers.first(name: "authorization")?.hasPrefix("AWS4-HMAC-SHA256") == true)
    if request.method == .PUT {
      #expect(key.hasPrefix("fingerprints/"))
      #expect(request.headers.first(name: "if-none-match") == "*")
      if objects[key] != nil { return .init(status: .preconditionFailed) }
      var bytes = Data()
      for try await chunk in try #require(request.body) {
        bytes.append(contentsOf: chunk.readableBytesView)
      }
      objects[key] = bytes
      writes += 1
      try await pauseIfRequested()
    } else if request.method == .DELETE {
      #expect(key.hasPrefix("fingerprints/"))
      #expect(url.queryItems?.contains(.init(name: "versionId", value: "reference")) == true)
      objects[key] = nil
      return .init(status: .noContent)
    } else if request.method == .GET {
      #expect(url.queryItems?.contains(.init(name: "versionId", value: revision)) == true)
      reads.append(key)
    }
    guard let bytes = objects[key] else { return .init(status: .notFound) }
    let checksum = Data(SHA256.hash(data: bytes)).base64EncodedString()
    if request.method == .PUT {
      #expect(request.headers.first(name: "x-amz-checksum-sha256") == checksum)
      // Some compatible stores return the checksum only on a versioned HEAD.
      return HTTPClientResponse(headers: ["x-amz-version-id": revision])
    }
    if request.method == .HEAD && key.hasPrefix("fingerprints/") && writes == 1 {
      if let items = url.queryItems {
        #expect(items.contains(.init(name: "versionId", value: revision)))
      }
    }
    return HTTPClientResponse(
      headers: [
        "content-length": String(bytes.count), "x-amz-version-id": revision,
        "x-amz-checksum-sha256": checksum,
      ],
      body: request.method == .GET ? .bytes(.init(bytes: bytes)) : .init()
    )
  }

  private func pauseIfRequested() async throws {
    guard pauseFirstWrite, writes == 1 else { return }
    do {
      try await Task.sleep(for: .seconds(30))
    } catch is CancellationError {
      cancelledPUT = true
      throw CancellationError()
    }
  }

  func replace(_ key: String, with bytes: Data) { objects[key] = bytes }
}

private struct JobResponse: Decodable {
  let jobID: UUID
  let status: String?
  let reference: FingerprintReference?
}

private func waitForJob(_ client: some TestClientProtocol, id: UUID) async throws -> JobResponse {
  let deadline = ContinuousClock.now + .seconds(5)
  while ContinuousClock.now < deadline {
    let response = try await client.execute(uri: "/fingerprint-jobs/\(id)", method: .get)
    #expect(response.status == .ok)
    let job = try JSONDecoder().decode(
      JobResponse.self, from: Data(response.body.readableBytesView))
    if job.status != "queued" && job.status != "running" { return job }
    try await Task.sleep(for: .milliseconds(10))
  }
  throw TestFailure.unavailable
}

private func submitGeneration(
  _ id: ArtifactID, client: some TestClientProtocol
) async throws -> UUID {
  let reply = try await client.execute(
    uri: "/artifacts/\(id.rawValue)/fingerprints", method: .post,
    body: .init(string: #"{"format":"json"}"#)
  )
  #expect(reply.status == .accepted)
  return try JSONDecoder().decode(JobResponse.self, from: Data(reply.body.readableBytesView)).jobID
}

private func registerJSON(_ repository: SQLiteArtifactRepository) async throws -> ArtifactID {
  try await repository.register(
    ArtifactRegistration(
      blob: .init(location: source, digest: jsonDigest, byteCount: UInt64(jsonBytes.count)),
      originalName: "data.json", storageChecksum: jsonDigest, fingerprint: nil
    )
  )
}

private func fastaRoot(
  _ record: ArtifactRecord, client: some TestClientProtocol, bucket: FingerprintBucket
) async throws -> Data {
  let reply = try await client.execute(
    uri: "/artifacts/\(record.id.rawValue)/fingerprints", method: .post,
    body: .init(string: #"{"format":"fasta","mode":"order-independent"}"#)
  )
  let job = try JSONDecoder().decode(
    JobResponse.self, from: Data(reply.body.readableBytesView))
  let result = try await waitForJob(client, id: job.jobID)
  let reference = try #require(result.reference)
  let saved = try #require(await bucket.objects[reference.blob.location.key])
  let file = try JSONDecoder().decode(StructuralFingerprintFile.self, from: saved)
  #expect(file.artifactDigest == record.handle.blob.digest)
  return file.rootDigest
}

@Suite("Structural fingerprint jobs")
struct StructuralFingerprintTests {
  @Test func fastaImportsShareOnlyIdenticalBytes() async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let bucket = FingerprintBucket()
    let repository = try SQLiteArtifactRepository(
      path: directory.appendingPathComponent("catalog.sqlite").path)
    let app = try await makeApplication(
      environment: s3TestEnvironment(in: directory), execute: bucket.execute)
    try await app.test(.router) { client in
      let first = Data(">a\nACGT\n>b\nTT\n".utf8)
      let reordered = Data(">b\nTT\n>a\nACGT\n".utf8)
      var records: [ArtifactRecord] = []
      for (name, bytes) in [("a.fa", first), ("renamed.fa", first), ("b.fa", reordered)] {
        let input = ArtifactUpload(
          sha256: Data(SHA256.hash(data: bytes)), byteCount: UInt64(bytes.count), originalName: name
        )
        let response = try await client.execute(
          uri: "/artifacts/uploads", method: .post, body: .init(bytes: JSONEncoder().encode(input)))
        #expect(response.status == .created)
        let body = Data(response.body.readableBytesView)
        let id: UUID
        if name == "renamed.fa" {
          let hit = try JSONDecoder().decode(ReusedUpload.self, from: body)
          #expect(hit.reused)
          let fields = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
          #expect(fields["url"] == nil)
          id = hit.artifactID
        } else {
          let grant = try JSONDecoder().decode(SignedUpload.self, from: body)
          id = grant.uploadID
          await bucket.replace("artifacts/\(id.uuidString.lowercased())", with: bytes)
        }
        let completion = try await client.execute(
          uri: "/artifacts/uploads/\(id)/complete", method: .post)
        #expect(completion.status == .ok)
        let record = try await repository.inspect(ArtifactID(id))
        #expect(record.registration.originalName == name)
        records.append(record)
      }
      #expect(Set(records.map(\.id)).count == 3)
      #expect(records[0].handle.blob == records[1].handle.blob)
      #expect(records[0].handle.blob.digest != records[2].handle.blob.digest)
      #expect(records[0].handle.blob.location != records[2].handle.blob.location)
      let root = try await fastaRoot(records[0], client: client, bucket: bucket)
      #expect(try await fastaRoot(records[2], client: client, bucket: bucket) == root)
      #expect(try await repository.inspect(records[1].id).fingerprint == nil)
    }
  }

  @Test func generatesAndVerifiesThroughServer() async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = try s3TestEnvironment(in: directory)
    let bucket = FingerprintBucket()
    let repository = try SQLiteArtifactRepository(
      path: directory.appendingPathComponent("catalog.sqlite").path)
    let id = try await registerJSON(repository)
    let application = try await makeApplication(environment: settings, execute: bucket.execute)
    try await application.test(.router) { client in
      let path = "/artifacts/\(id.rawValue)"
      let missing = try await client.execute(uri: path + "/verify", method: .post)
      #expect(missing.status == .conflict)
      let invalid = try await client.execute(
        uri: path + "/fingerprints", method: .post,
        body: .init(string: #"{"format":"json","mode":"read-multiset"}"#)
      )
      #expect(invalid.status == .badRequest)
      let generate = try await client.execute(
        uri: path + "/fingerprints", method: .post, body: .init(string: #"{"format":"json"}"#)
      )
      #expect(generate.status == .accepted)
      let created = try JSONDecoder().decode(
        JobResponse.self, from: Data(generate.body.readableBytesView))
      let result = try await waitForJob(client, id: created.jobID)
      #expect(result.status == "generated")
      let reference = try #require(result.reference)
      let record = try await repository.inspect(id)
      #expect(record.integrity == .unverified)
      #expect(record.fingerprint == reference)
      let saved = try #require(await bucket.objects[reference.blob.location.key])
      let file = try JSONDecoder().decode(StructuralFingerprintFile.self, from: saved)
      #expect(file.rootDigest == (try Fingerprinter(format: .json).digest(.bytes(jsonBytes))))
      #expect(file.artifactDigest == jsonDigest)
      let duplicate = try await client.execute(
        uri: path + "/fingerprints", method: .post, body: .init(string: #"{"format":"json"}"#)
      )
      #expect(duplicate.status == .conflict)
      let verify = try await client.execute(uri: path + "/verify", method: .post)
      #expect(verify.status == .accepted)
      let verification = try JSONDecoder().decode(
        JobResponse.self, from: Data(verify.body.readableBytesView))
      #expect(try await waitForJob(client, id: verification.jobID).status == "matched")
      #expect(await bucket.writes == 1)
      #expect(await bucket.reads == [source.key, source.key, reference.blob.location.key])
      #expect(try await repository.inspect(id).fingerprint == reference)
    }
  }

  @Test func cancellationStopsRunningPublicationAndSkipsQueuedJobs() async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = try s3TestEnvironment(in: directory)
    let bucket = FingerprintBucket(pauseFirstWrite: true)
    let repository = try SQLiteArtifactRepository(
      path: directory.appendingPathComponent("catalog.sqlite").path)
    let first = try await registerJSON(repository)
    let second = try await registerJSON(repository)
    let app = try await makeApplication(environment: settings, execute: bucket.execute)
    try await app.test(.router) { client in
      let running = try await submitGeneration(first, client: client)
      let deadline = ContinuousClock.now + .seconds(5)
      while await bucket.writes == 0 && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
      }
      #expect(await bucket.writes == 1)
      let queued = try await submitGeneration(second, client: client)
      #expect(try await repository.job(FingerprintJobID(queued)).status == .queued)
      for job in [queued, running, running] {
        let reply = try await client.execute(uri: "/fingerprint-jobs/\(job)", method: .delete)
        #expect(reply.status == .noContent)
        #expect(try await waitForJob(client, id: job).status == "cancelled")
      }
      let retry = try await submitGeneration(first, client: client)
      #expect(try await waitForJob(client, id: retry).status == "generated")
      #expect(await bucket.cancelledPUT)
      #expect(await bucket.writes == 2)
      let remaining = await bucket.objects
      #expect(remaining["fingerprints/\(running.uuidString.lowercased()).json"] == nil)
      #expect(remaining[source.key] == jsonBytes)
      #expect(try await repository.inspect(second).fingerprint == nil)
      let late = try await client.execute(uri: "/fingerprint-jobs/\(retry)", method: .delete)
      #expect(late.status == .conflict)
      let missing = try await client.execute(uri: "/fingerprint-jobs/\(UUID())", method: .delete)
      #expect(missing.status == .notFound)
    }
  }

  @Test func checksumMismatchPreventsGeneration() async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = try s3TestEnvironment(in: directory)
    let bucket = FingerprintBucket()
    await bucket.replace(source.key, with: Data("different".utf8))
    let repository = try SQLiteArtifactRepository(
      path: directory.appendingPathComponent("catalog.sqlite").path)
    let id = try await registerJSON(repository)
    let app = try await makeApplication(environment: settings, execute: bucket.execute)
    try await app.test(.router) { client in
      let result = try await client.execute(
        uri: "/artifacts/\(id.rawValue)/fingerprints", method: .post,
        body: .init(string: #"{"format":"json"}"#)
      )
      #expect(result.status == .conflict)
      #expect(try await repository.inspect(id).integrity.isInvalidated)
      #expect(try await repository.jobs(for: id).isEmpty)
      #expect(await bucket.reads.isEmpty)
      #expect(await bucket.writes == 0)
    }
  }

  @Test func onlyCompatibleRootMismatchInvalidates() async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = try s3TestEnvironment(in: directory)
    let bucket = FingerprintBucket()
    let repository = try SQLiteArtifactRepository(
      path: directory.appendingPathComponent("catalog.sqlite").path)
    let app = try await makeApplication(environment: settings, execute: bucket.execute)
    try await app.test(.router) { client in
      let future = FingerprintProfile(format: "json", algorithm: "structural", schemaVersion: 2)
      for profile in [future, jsonProfile] {
        let id = try await registerJSON(repository)
        let file = StructuralFingerprintFile(
          profile: profile, artifactDigest: jsonDigest, rootDigest: Data(repeating: 0, count: 32)
        )
        let bytes = try JSONEncoder().encode(file)
        let key = "fingerprints/\(id.rawValue)"
        await bucket.replace(key, with: bytes)
        let location = ArtifactLocation(
          storage: source.storage, key: key, revision: .version("reference"))
        let digest = ArtifactDigest(algorithm: "sha256", bytes: Data(SHA256.hash(data: bytes)))
        let saved = FingerprintReference(
          artifactDigest: jsonDigest,
          blob: .init(location: location, digest: digest, byteCount: UInt64(bytes.count)),
          profile: profile
        )
        try await repository.attachFingerprint(saved, to: id)
        let reply = try await client.execute(uri: "/artifacts/\(id.rawValue)/verify", method: .post)
        let job = try JSONDecoder().decode(
          JobResponse.self, from: Data(reply.body.readableBytesView))
        let result = try await waitForJob(client, id: job.jobID)
        #expect(result.status == (profile == future ? "inconclusive" : "mismatched"))
        let record = try await repository.inspect(id)
        #expect(record.integrity.isInvalidated == (profile == jsonProfile))
        #expect(record.fingerprint == saved)
      }
    }
  }

  @Test func startupRecoversInterruptedGenerationAndReusesPublishedFile() async throws {
    let directory = try s3TestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = try s3TestEnvironment(in: directory)
    let bucket = FingerprintBucket()
    let repository = try SQLiteArtifactRepository(
      path: directory.appendingPathComponent("catalog.sqlite").path)
    let id = try await registerJSON(repository)
    let config = try await ServerConfiguration.load(environment: settings)
    let storage = try S3ArtifactStorage(
      configuration: #require(config.storage), environment: settings, execute: bucket.execute
    )
    let catalog = ArtifactCatalog(
      repository: repository, storage: storage, dispatcher: RecordingDispatcher())
    let job = try await catalog.generateFingerprint(id, profile: jsonProfile)
    #expect(try await catalog.generateFingerprint(id, profile: jsonProfile) == job)
    let old = try await repository.claim(repository.job(job))
    let file = StructuralFingerprintFile(
      profile: jsonProfile, artifactDigest: jsonDigest,
      rootDigest: try Fingerprinter(format: .json).digest(.bytes(jsonBytes))
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let published = try await storage.publishFingerprint(encoder.encode(file), job: job)
    let app = try await makeApplication(environment: settings, execute: bucket.execute)
    try await app.test(.router) { client in
      let result = try await waitForJob(client, id: job.rawValue)
      #expect(result.reference?.blob == published)
      #expect(await bucket.writes == 1)
      await #expect(throws: ArtifactCatalogError.jobSuperseded(job)) {
        try await repository.finish(old, status: .failed(reason: "stale"))
      }
      await bucket.replace(published.location.key, with: Data("damaged".utf8))
      let verify = try await client.execute(uri: "/artifacts/\(id.rawValue)/verify", method: .post)
      let verification = try JSONDecoder().decode(
        JobResponse.self, from: Data(verify.body.readableBytesView))
      #expect(try await waitForJob(client, id: verification.jobID).status == "failed")
      #expect(try await repository.inspect(id).integrity == .unverified)
    }
  }
}
