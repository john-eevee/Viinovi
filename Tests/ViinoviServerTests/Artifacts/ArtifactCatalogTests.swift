import Foundation
import Testing

@testable import ViinoviAdapters
@testable import ViinoviCore

@Suite("Artifact catalog")
struct ArtifactCatalogTests {
  @Test func registrationAndResolution() async throws {
    let catalog = try makeCatalog(storage: RecordingStorage())
    let first = try await catalog.register(registration())
    let second = try await catalog.register(registration())
    #expect(first != second)
    let handle = try await catalog.resolve(first)
    #expect(handle.blob == blob)
    #expect(try await catalog.inspect(first).integrity == .unverified)
    #expect(try await catalog.resolve(second).blob.digest == blob.digest)
    #expect(try await catalog.repository.jobs(for: first).isEmpty)
    let missing = ArtifactID()
    await #expect(throws: ArtifactCatalogError.unknownArtifact(missing)) {
      try await catalog.inspect(missing)
    }
    let missingJob = FingerprintJobID()
    await #expect(throws: ArtifactCatalogError.unknownJob(missingJob)) {
      try await catalog.repository.job(missingJob)
    }
  }

  @Test func rejectsInvalidRegistrationAndReference() async throws {
    let catalog = try makeCatalog(storage: RecordingStorage())
    let invalid = ArtifactRegistration(
      blob: .init(
        location: .init(storage: "", key: "x", revision: .immutableKey),
        digest: blob.digest, byteCount: 3
      ), originalName: nil, storageChecksum: nil, fingerprint: nil
    )
    await #expect(throws: ArtifactCatalogError.invalidRegistration) {
      try await catalog.register(invalid)
    }
    let id = try await catalog.register(registration(fingerprint: nil))
    await #expect(throws: ArtifactCatalogError.missingReference(id)) {
      try await catalog.fingerprint(id)
    }
    let wrong = FingerprintReference(
      artifactDigest: digest(fingerprintFile), blob: reference.blob, profile: reference.profile
    )
    await #expect(throws: ArtifactCatalogError.invalidReference) {
      try await catalog.attachFingerprint(wrong, to: id)
    }
    try await catalog.attachFingerprint(reference, to: id)
    #expect(try await catalog.inspect(id).fingerprint == reference)
    await #expect(throws: ArtifactCatalogError.referenceAlreadyAttached(id)) {
      try await catalog.attachFingerprint(reference, to: id)
    }
  }

  @Test func checksumMetadataMatchesWithoutDownload() async throws {
    let storage = RecordingStorage(checksum: blob.digest)
    let catalog = try makeCatalog(storage: storage)
    let id = try await catalog.register(registration())
    #expect(try await catalog.checksum(id) == .matched(blob.digest))
    #expect(await storage.downloads.isEmpty)
    #expect(try await catalog.inspect(id).integrity == .unverified)
  }

  @Test func comparesProviderChecksumWithMatchingAlgorithm() async throws {
    let expected = digest(content, algorithm: "provider")
    let storage = RecordingStorage(checksum: expected)
    let catalog = try makeCatalog(storage: storage)
    let id = try await catalog.register(registration(checksum: expected))
    #expect(try await catalog.checksum(id) == .matched(expected))
    await storage.setChecksum(digest(content, algorithm: "other"))
    #expect(try await catalog.checksum(id) == .unavailable)
    let staged = try await catalog.fetch(id)
    #expect(try Data(contentsOf: staged.fileURL) == content)
    try staged.discard()
  }

  @Test func malformedProvidedChecksumStopsDispatch() async throws {
    let storage = RecordingStorage(checksum: digest(Data()))
    let catalog = try makeCatalog(storage: storage)
    let id = try await catalog.register(registration())
    await #expect(throws: ArtifactCatalogError.invalidStorageChecksum) {
      try await catalog.fingerprint(id)
    }
    #expect(try await catalog.repository.queuedRequests().isEmpty)
    #expect(try await catalog.inspect(id).integrity == .unverified)
  }

  @Test func checksumMismatchStopsDispatchAndFetch() async throws {
    let actual = digest(Data([9]))
    let storage = RecordingStorage(checksum: actual)
    let dispatcher = RecordingDispatcher()
    let catalog = try makeCatalog(storage: storage, dispatcher: dispatcher)
    let id = try await catalog.register(registration())
    await #expect(throws: ArtifactCatalogError.checksumMismatch(id)) {
      try await catalog.fingerprint(id)
    }
    #expect(try await catalog.repository.queuedRequests().isEmpty)
    #expect(await dispatcher.submissions.isEmpty)
    #expect(await storage.downloads.isEmpty)
    let inspected = try await catalog.inspect(id)
    guard case .invalidated(let reason, _) = inspected.integrity else {
      Issue.record("Expected quarantine")
      return
    }
    #expect(reason == .checksumMismatch(expected: blob.digest, actual: actual))
    #expect(inspected.fingerprint == reference)
    await #expect(throws: ArtifactCatalogError.invalidated(id)) {
      try await catalog.fetch(id)
    }
    await #expect(throws: ArtifactCatalogError.invalidated(id)) {
      try await catalog.resolve(id)
    }
    try await catalog.invalidate(id, reason: .manual(reason: "do not overwrite"))
    #expect(try await catalog.inspect(id).integrity == inspected.integrity)
  }

}
