import Foundation
import Testing

@testable import ViinoviAdapters
@testable import ViinoviCore

let artifactLocation = ArtifactLocation(
  storage: "test", key: "object", revision: .version("v1")
)
let referenceLocation = ArtifactLocation(
  storage: "test", key: "reference", revision: .immutableKey
)
let content = Data([1, 2, 3])
let fingerprintFile = Data([4, 5])
// A deliberately trivial test digest. Production adapters must compute a real byte digest.
func digest(_ bytes: Data, algorithm: String = "test") -> ArtifactDigest {
  ArtifactDigest(algorithm: algorithm, bytes: bytes)
}

let blob = ArtifactBlob(
  location: artifactLocation, digest: digest(content), byteCount: UInt64(content.count)
)
let reference = FingerprintReference(
  artifactDigest: blob.digest,
  blob: .init(
    location: referenceLocation, digest: digest(fingerprintFile),
    byteCount: UInt64(fingerprintFile.count)
  ),
  profile: .init(format: "fasta", algorithm: "structural", schemaVersion: 1)
)

func registration(
  checksum: ArtifactDigest? = nil, fingerprint: FingerprintReference? = reference
) -> ArtifactRegistration {
  ArtifactRegistration(
    blob: blob, originalName: "reads.fasta", storageChecksum: checksum, fingerprint: fingerprint
  )
}

enum TestFailure: Error, Equatable {
  case unavailable
}

actor RecordingStorage: ArtifactStorage {
  var checksum: ArtifactDigest?
  var replacement: Data?
  var referenceReplacement: Data?
  var metadataLocation = artifactLocation
  var downloadLocation: ArtifactLocation?
  var failMetadata = false
  var metadataCalls = 0
  var downloads: [ArtifactLocation] = []

  init(checksum: ArtifactDigest? = nil) {
    self.checksum = checksum
  }

  func setChecksum(_ checksum: ArtifactDigest?) { self.checksum = checksum }
  func replaceArtifact(with bytes: Data) { replacement = bytes }
  func replaceReference(with bytes: Data) { referenceReplacement = bytes }
  func setMetadataLocation(_ location: ArtifactLocation) { metadataLocation = location }
  func setDownloadLocation(_ location: ArtifactLocation) { downloadLocation = location }
  func setMetadataFailure() { failMetadata = true }

  func metadata(for location: ArtifactLocation) throws -> ArtifactStorageMetadata {
    metadataCalls += 1
    if failMetadata { throw TestFailure.unavailable }
    return ArtifactStorageMetadata(location: metadataLocation, checksum: checksum)
  }

  func download(
    _ location: ArtifactLocation, to destination: URL, digestAlgorithm: String,
    checksumAlgorithm: String?
  ) throws -> ArtifactDownload {
    downloads.append(location)
    let bytes =
      location == artifactLocation
      ? replacement ?? content : referenceReplacement ?? fingerprintFile
    try bytes.write(to: destination)
    return ArtifactDownload(
      location: downloadLocation ?? location, digest: digest(bytes, algorithm: digestAlgorithm),
      byteCount: UInt64(bytes.count),
      storageChecksum: checksumAlgorithm.map { digest(bytes, algorithm: $0) }
    )
  }
}

actor RecordingWorker: FingerprintWorker {
  var calls = 0
  let comparison: FingerprintComparison
  let fails: Bool

  init(_ comparison: FingerprintComparison = .matched, fails: Bool = false) {
    self.comparison = comparison
    self.fails = fails
  }

  func compare(
    artifact: URL, against reference: URL, expected: FingerprintReference
  ) throws -> FingerprintComparison {
    calls += 1
    #expect(try Data(contentsOf: artifact) == content)
    #expect(try Data(contentsOf: reference) == fingerprintFile)
    #expect(expected.profile.format == "fasta")
    if fails { throw TestFailure.unavailable }
    return comparison
  }
}

actor InvalidatingWorker: FingerprintWorker {
  let catalog: ArtifactCatalog
  let artifactID: ArtifactID

  init(catalog: ArtifactCatalog, artifactID: ArtifactID) {
    self.catalog = catalog
    self.artifactID = artifactID
  }

  func compare(
    artifact: URL, against reference: URL, expected: FingerprintReference
  ) async throws -> FingerprintComparison {
    try await catalog.invalidate(artifactID, reason: .manual(reason: "quarantine"))
    return .matched
  }
}

actor CancellingWorker: FingerprintWorker {
  func compare(
    artifact: URL, against reference: URL, expected: FingerprintReference
  ) throws -> FingerprintComparison {
    withUnsafeCurrentTask { $0?.cancel() }
    try Task.checkCancellation()
    return .matched
  }
}

actor RecordingDispatcher: FingerprintDispatcher {
  var submissions: [FingerprintJob] = []
  var cancellations: [FingerprintJobID] = []
  var fails = false

  func setFailure(_ fails: Bool) { self.fails = fails }

  func cancel(_ id: FingerprintJobID) { cancellations.append(id) }

  func submit(_ job: FingerprintJob) throws {
    if fails { throw TestFailure.unavailable }
    submissions.append(job)
  }
}

func makeCatalog(
  storage: RecordingStorage = RecordingStorage(),
  dispatcher: RecordingDispatcher = RecordingDispatcher(),
  path: String = ":memory:"
) throws -> ArtifactCatalog {
  ArtifactCatalog(
    repository: try SQLiteArtifactRepository(path: path), storage: storage, dispatcher: dispatcher
  )
}

extension ArtifactCatalog {
  /// Deliver the actual envelope submitted to the transport.
  func runSubmittedJob(
    _ id: FingerprintJobID, using worker: any FingerprintWorker
  ) async throws -> FingerprintJob {
    let recorder = try #require(dispatcher as? RecordingDispatcher)
    let submissions = await recorder.submissions
    let job = try #require(submissions.first { $0.id == id })
    return try await runFingerprintJob(job, using: worker)
  }
}
