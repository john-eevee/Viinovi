import Foundation

/// Logical identity of a registration, independent of its filename and storage address.
struct ArtifactID: Codable, Hashable, Sendable {
  let rawValue: UUID

  init(_ rawValue: UUID = UUID()) {
    self.rawValue = rawValue
  }
}

/// Exact byte digest. The algorithm is a canonical identifier and the digest is raw bytes.
/// A structural fingerprint is not a byte digest.
struct ArtifactDigest: Codable, Hashable, Sendable {
  let algorithm: String
  let bytes: Data

  var isValid: Bool {
    !algorithm.isEmpty && !bytes.isEmpty
  }
}

/// An address pinned to an immutable object. A connector must honor the revision.
struct ArtifactLocation: Codable, Hashable, Sendable {
  enum Revision: Codable, Hashable, Sendable {
    case version(String)
    case immutableKey
  }

  let storage: String
  let key: String
  let revision: Revision

  /// A stable SQLite key across processes, including the exact revision.
  func indexKey() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(self)
  }

  var isValid: Bool {
    guard !storage.isEmpty, !key.isEmpty else { return false }
    if case .version(let value) = revision { return !value.isEmpty }
    return true
  }
}

/// Identifies the exact bytes and length of an immutable object, not its filename.
struct ArtifactBlob: Codable, Hashable, Sendable {
  let location: ArtifactLocation
  let digest: ArtifactDigest
  let byteCount: UInt64

  var isValid: Bool {
    location.isValid && digest.isValid
  }
}

/// Identifies the fingerprint representation and comparison semantics.
struct FingerprintProfile: Codable, Hashable, Sendable {
  let format: String
  let algorithm: String
  let schemaVersion: UInt32

  var isValid: Bool {
    !format.isEmpty && !algorithm.isEmpty && schemaVersion > 0
  }
}

/// A preserved fingerprint file, bound to the artifact's immutable byte identity.
struct FingerprintReference: Codable, Hashable, Sendable {
  let artifactDigest: ArtifactDigest
  let blob: ArtifactBlob
  let profile: FingerprintProfile

  var isValid: Bool {
    artifactDigest.isValid && blob.isValid && profile.isValid
  }
}

/// Registers an already published immutable object. Original names are descriptive only.
struct ArtifactRegistration: Codable, Equatable, Sendable {
  let blob: ArtifactBlob
  let originalName: String?
  /// An optional expected whole-object checksum captured from the storage provider at import.
  let storageChecksum: ArtifactDigest?
  let fingerprint: FingerprintReference?

  var isValid: Bool {
    guard blob.isValid, storageChecksum?.isValid != false else { return false }
    if let checksum = storageChecksum, checksum.algorithm == blob.digest.algorithm {
      guard checksum == blob.digest else { return false }
    }
    guard let fingerprint else { return true }
    return fingerprint.isValid && fingerprint.artifactDigest == blob.digest
  }
}

/// Evidence of the optional cheap metadata check.
enum ChecksumVerification: Codable, Equatable, Sendable {
  case matched(ArtifactDigest)
  case unavailable
  case mismatched(expected: ArtifactDigest, actual: ArtifactDigest)
}

/// Evidence justifying quarantine of the registered artifact.
enum ArtifactInvalidation: Codable, Equatable, Sendable {
  case checksumMismatch(expected: ArtifactDigest, actual: ArtifactDigest)
  case fingerprintMismatch(job: FingerprintJobID, detail: String)
  case manual(reason: String)
}

/// Integrity is deliberately independent of any verification job state.
enum ArtifactIntegrity: Codable, Equatable, Sendable {
  case unverified
  case verified(job: FingerprintJobID, timestamp: Date)
  case invalidated(ArtifactInvalidation, timestamp: Date)

  var isInvalidated: Bool {
    if case .invalidated = self { return true }
    return false
  }
}

/// An append-only observation about a registration. A failed transfer is not proof of corruption.
enum ArtifactObservation: Codable, Equatable, Sendable {
  case checksum(ChecksumVerification, timestamp: Date)
  case transferRejected(timestamp: Date)
  case referenceAttached(timestamp: Date)
  case invalidated(ArtifactInvalidation, timestamp: Date)
}

/// A catalog snapshot for inspection. Consumers cannot change the catalog by editing this value.
struct ArtifactRecord: Codable, Equatable, Sendable {
  let id: ArtifactID
  let registration: ArtifactRegistration
  let registeredAt: Date
  var fingerprint: FingerprintReference?
  var integrity: ArtifactIntegrity = .unverified
  var observations: [ArtifactObservation] = []

  /// The address and exact content identity needed to resolve this registration.
  var handle: ArtifactHandle {
    ArtifactHandle(id: id, blob: registration.blob)
  }
}

/// Resolved reference, not a promise that the content is currently trustworthy.
struct ArtifactHandle: Codable, Equatable, Sendable {
  let id: ArtifactID
  let blob: ArtifactBlob
}

enum ArtifactCatalogError: Error, Equatable, Sendable {
  case invalidRegistration
  case invalidReference
  case unsupportedProfile
  case generationInProgress(ArtifactID)
  case unknownArtifact(ArtifactID)
  case invalidated(ArtifactID)
  case missingReference(ArtifactID)
  case referenceAlreadyAttached(ArtifactID)
  case storageLocationMismatch
  case invalidStorageChecksum
  case checksumMismatch(ArtifactID)
  case transferMismatch
  case referenceTransferMismatch
  case unknownJob(FingerprintJobID)
  case jobAlreadyFinished(FingerprintJobID)
  case jobNotQueued(FingerprintJobID)
  case jobSuperseded(FingerprintJobID)
  case unsupportedCatalogVersion(Int)
  case invalidCatalogState
}
