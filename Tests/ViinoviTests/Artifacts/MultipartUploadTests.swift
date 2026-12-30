import AsyncHTTPClient
import Crypto
import Foundation
import HummingbirdTesting
import Testing

@testable import Viinovi

private let boundary = MultipartPlan.singlePutLimit
private let large = ArtifactUpload(
  sha256: Data(repeating: 0, count: 32), byteCount: boundary + 1, originalName: "reads"
)
private let session = MultipartSession(providerID: "upload+/=1")

private func backend(
  _ execute: @escaping S3ArtifactStorage.Execute
) throws -> S3ArtifactStorage {
  try S3ArtifactStorage(
    configuration: .init(
      endpoint: "https://s3.example.org", bucket: "research", region: "us-east-1",
      pathStyle: true, uploadTTLSeconds: 60, catalogPath: "catalog.sqlite"
    ),
    environment: ["AWS_ACCESS_KEY_ID": "test", "AWS_SECRET_ACCESS_KEY": "secret"],
    execute: execute
  )
}

private func xmlResponse(_ xml: String) -> HTTPClientResponse {
  HTTPClientResponse(body: .bytes(.init(string: xml)))
}

private func initiated() -> HTTPClientResponse {
  xmlResponse(
    """
    <InitiateMultipartUploadResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
    <UploadId>\(session.providerID)</UploadId></InitiateMultipartUploadResult>
    """)
}

private func part(_ number: Int, size: UInt64) -> String {
  "<Part><PartNumber>\(number)</PartNumber><ETag>&quot;tag\(number)&quot;</ETag>"
    + "<Size>\(size)</Size></Part>"
}

private func listed(_ parts: String, marker: Int? = nil) -> HTTPClientResponse {
  let next = marker.map { "<NextPartNumberMarker>\($0)</NextPartNumberMarker>" } ?? ""
  return xmlResponse(
    """
    <ListPartsResult><IsTruncated>\(marker != nil)</IsTruncated>\(next)\(parts)</ListPartsResult>
    """)
}

@Suite("Resumable multipart uploads")
struct MultipartUploadTests {
  @Test func streamsOnlyTheSignedPartRanges() async throws {
    let directory = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent(".build").appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("output")
    let size: UInt64 = 64 * 1024 * 1024 + 1
    try Data([1]).write(to: file)
    let writer = try FileHandle(forWritingTo: file)
    try writer.seek(toOffset: size - 1)
    try writer.write(contentsOf: Data([2]))
    try writer.close()
    let storage = try backend { request in
      #expect(request.method == .PUT)
      let first = request.url.contains("partNumber=1")
      var count = 0
      var leading: UInt8?
      for try await chunk in try #require(request.body) {
        if count == 0 { leading = chunk.readableBytesView.first }
        count += chunk.readableBytes
      }
      #expect(leading == (first ? 1 : 2))
      #expect(count == (first ? Int(size) - 1 : 1))
      return HTTPClientResponse(status: .ok)
    }
    let repository = try SQLiteArtifactRepository(path: ":memory:")
    let uploads = ArtifactUploads(storage: storage, repository: repository)
    let id = ArtifactID()
    let request = ArtifactUpload(sha256: large.sha256, byteCount: size, originalName: nil)
    try await repository.reserve(
      PendingUpload(storage: storage.bucket.absoluteString, request: request, multipart: session),
      id: id)
    let grant = MultipartGrant(
      uploadID: id.rawValue, partSize: size - 1, partCount: 2, uploadedParts: [], assembled: false)
    try await uploads.upload(file, size: size, grant: .multipart(grant))
  }

  @Test func boundariesAndPartRanges() async throws {
    let uploads = ArtifactUploads(
      storage: try backend { _ in initiated() },
      repository: try SQLiteArtifactRepository(path: ":memory:")
    )
    let exact = ArtifactUpload(sha256: large.sha256, byteCount: boundary, originalName: nil)
    guard case .single = try await uploads.begin(exact) else {
      Issue.record("Expected a single PUT at the size limit")
      return
    }
    let maxSize = MultipartPlan.maximumSize
    let maximum = MultipartPlan(byteCount: maxSize)
    #expect(maximum.partCount == 10_000)
    #expect(maximum.partSize == boundary)
    #expect(try maximum.range(for: 10_000).upperBound == maxSize)
    let tooLarge = ArtifactUpload(sha256: large.sha256, byteCount: maxSize + 1, originalName: nil)
    await #expect(throws: UploadError.invalidRequest) { try await uploads.begin(tooLarge) }
    let grant = try await uploads.begin(large)
    let id = ArtifactID(grant.uploadID)
    let last = try await uploads.signPart(id, number: 81)
    #expect(last.byteCount == 1)
    #expect(last.offset == boundary)
    #expect(last.url.absoluteString.contains("uploadId=upload%2B%2F%3D1"))
    #expect(last.url.absoluteString.contains("partNumber=81"))
    #expect(last.url.absoluteString.contains("X-Amz-Expires=60"))
    await #expect(throws: UploadError.invalidRequest) { try await uploads.signPart(id, number: 0) }
    await #expect(throws: UploadError.invalidRequest) { try await uploads.signPart(id, number: 82) }
  }

  @Test func resumeReadsAllPagesAndReplacesWrongSizeParts() async throws {
    let plan = MultipartPlan(byteCount: large.byteCount)
    let storage = try backend { request in
      if request.method == .POST { return initiated() }
      if request.url.contains("part-number-marker=2") { return listed(part(81, size: 1)) }
      return listed(part(1, size: plan.partSize) + part(2, size: 7), marker: 2)
    }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("catalog.sqlite").path
    let first = ArtifactUploads(
      storage: storage, repository: try SQLiteArtifactRepository(path: path))
    let grant = try await first.begin(large)
    let id = ArtifactID(grant.uploadID)
    let resumed = ArtifactUploads(
      storage: storage, repository: try SQLiteArtifactRepository(path: path))
    let progress = try #require(try await resumed.progress(id))
    #expect(progress.uploadedParts == [1, 81])
    let replacement = try await resumed.signPart(id, number: 2)
    #expect(replacement.offset == plan.partSize)
    await #expect(throws: UploadError.incomplete) { try await resumed.complete(id) }
    await #expect(throws: ArtifactCatalogError.unknownArtifact(id)) {
      try await resumed.repository.inspect(id)
    }
  }

  @Test func lostCompletionResponseRecoversVersionWithoutTrustingMetadata() async throws {
    let storage = try backend { request in
      if request.method == .POST { return initiated() }
      if request.method == .HEAD {
        return HTTPClientResponse(headers: ["x-amz-version-id": "pinned"])
      }
      if request.url.contains("uploadId=") { return HTTPClientResponse(status: .notFound) }
      #expect(request.url.contains("versionId=pinned"))
      return validObject()
    }
    let repository = try SQLiteArtifactRepository(path: ":memory:")
    let uploads = ArtifactUploads(storage: storage, repository: repository)
    let grant = try await uploads.begin(large)
    let id = ArtifactID(grant.uploadID)
    #expect(try await uploads.progress(id)?.assembled == true)
    // The recovered object is too short. The server must reject it.
    await #expect(throws: S3Error.uploadMismatch) { try await uploads.complete(id) }
    await #expect(throws: ArtifactCatalogError.unknownArtifact(id)) {
      try await repository.inspect(id)
    }
  }

  @Test func embeddedCompletionErrorNeverPublishes() async throws {
    let plan = MultipartPlan(byteCount: large.byteCount)
    let storage = try backend { request in
      if request.url.contains("uploads=") { return initiated() }
      if request.method == .GET {
        let parts = (1...80).map { part($0, size: plan.partSize) }.joined()
        return listed(parts + part(81, size: 1))
      }
      #expect(request.method == .POST)
      #expect(request.headers.first(name: "if-none-match") == "*")
      return xmlResponse("<Error><Code>InvalidPart</Code></Error>")
    }
    let uploads = ArtifactUploads(
      storage: storage, repository: try SQLiteArtifactRepository(path: ":memory:"))
    let grant = try await uploads.begin(large)
    let id = ArtifactID(grant.uploadID)
    await #expect(throws: S3Error.invalidMetadata) { try await uploads.complete(id) }
    #expect(try await uploads.repository.pending(id)?.multipart?.location == nil)
  }

  @Test func interruptedVerificationRetriesOnlyPinnedRead() async throws {
    let input = ArtifactUpload(
      sha256: Data(SHA256.hash(data: Data("sample".utf8))), byteCount: 6, originalName: nil)
    let repository = try SQLiteArtifactRepository(path: ":memory:")
    let id = ArtifactID()
    // A small two-chunk transfer exercises the same verification path as a large upload.
    let storage = try backend { request in
      if request.method == .GET && request.url.contains("uploadId=") {
        return listed(part(1, size: 6))
      }
      if request.method == .POST {
        var response = xmlResponse("<CompleteMultipartUploadResult/>")
        response.headers.add(name: "x-amz-version-id", value: "pinned")
        return response
      }
      throw TestFailure.unavailable
    }
    try await repository.reserve(
      PendingUpload(storage: storage.bucket.absoluteString, request: input, multipart: session),
      id: id
    )
    let uploads = ArtifactUploads(storage: storage, repository: repository)
    await #expect(throws: S3Error.unavailable) { try await uploads.complete(id) }
    #expect(try await uploads.progress(id)?.assembled == true)
    let corrupted = try backend { request in
      #expect(request.url.contains("versionId=pinned"))
      return HTTPClientResponse(
        headers: [
          "x-amz-version-id": "pinned", "x-amz-checksum-sha256": input.sha256.base64EncodedString(),
        ],
        body: .bytes(.init(string: "wrong!"))
      )
    }
    let retry = ArtifactUploads(storage: corrupted, repository: repository)
    await #expect(throws: S3Error.uploadMismatch) { try await retry.complete(id) }
    await #expect(throws: ArtifactCatalogError.unknownArtifact(id)) {
      try await repository.inspect(id)
    }
    #expect(try await repository.canonical(input, storage: storage.bucket.absoluteString) == nil)
    let valid = try backend { try verifiedObject($0) }
    let recovered = ArtifactUploads(storage: valid, repository: repository)
    #expect(try await recovered.complete(id) == id)
    #expect(try await recovered.complete(id) == id)
    let record = try await repository.inspect(id)
    #expect(record.handle.blob.digest.bytes == input.sha256)
    #expect(record.registration.storageChecksum == nil)
    #expect(record.handle.blob.location.revision == .version("pinned"))
    let hit = try await recovered.begin(input)
    #expect(
      try await repository.inspect(ArtifactID(hit.uploadID)).handle.blob == record.handle.blob)
  }
}

private func verifiedObject(_ request: HTTPClientRequest) throws -> HTTPClientResponse {
  #expect(request.url.contains("versionId=pinned"))
  if request.method == .HEAD {
    return HTTPClientResponse(headers: [
      "x-amz-version-id": "pinned", "content-length": "6",
      "x-amz-checksum-sha256": "composite-2", "x-amz-checksum-type": "COMPOSITE",
    ])
  }
  #expect(request.method == .GET)
  return validObject()
}

private func validObject() -> HTTPClientResponse {
  HTTPClientResponse(
    headers: ["x-amz-version-id": "pinned", "x-amz-checksum-type": "COMPOSITE"],
    body: .stream(
      AsyncStream { continuation in
        continuation.yield(.init(string: "sam"))
        continuation.yield(.init(string: "ple"))
        continuation.finish()
      })
  )
}
