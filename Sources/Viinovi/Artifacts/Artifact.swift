import Foundation

/// Logical identity of a registration, independent of its filename and storage address.
///
/// Registrations sharing identical bytes and a pinned storage location still own distinct IDs.
/// The ID is allocated locally when the registration is created.
struct ArtifactID: Codable, Hashable, Sendable {
  /// The underlying UUID persisted and transported for this registration.
  let rawValue: UUID

  /// Creates a logical artifact identifier.
  ///
  /// - Parameter rawValue: The UUID to wrap. Omit it to generate a new random identifier.
  init(_ rawValue: UUID = UUID()) {
    self.rawValue = rawValue
  }
}

/// Exact byte digest. The algorithm is a canonical identifier and the digest is raw bytes.
/// A structural fingerprint is not a byte digest.
struct ArtifactDigest: Codable, Hashable, Sendable {
  /// Canonical algorithm name, such as `sha256`. Digests are comparable only within one
  /// algorithm.
  let algorithm: String
  /// Raw digest bytes with no text encoding applied.
  let bytes: Data

  /// Whether the algorithm name and digest bytes are both present.
  ///
  /// This checks structural completeness only. It does not validate the digest length or
  /// whether the algorithm is supported by a storage connector.
  var isValid: Bool {
    !algorithm.isEmpty && !bytes.isEmpty
  }
}

/// An address pinned to an immutable object. A connector must honor the revision.
struct ArtifactLocation: Codable, Hashable, Sendable {
  /// The immutable revision that pins a key within its storage namespace.
  enum Revision: Codable, Hashable, Sendable {
    /// A provider-assigned version token, such as an S3 version ID.
    ///
    /// Every read must request this exact revision rather than the current version of a key.
    case version(String)
    /// A key whose object is immutable by storage contract, so no separate token is stored.
    case immutableKey
  }

  /// Storage namespace identifier, such as a bucket URL.
  let storage: String
  /// Object key within the storage namespace.
  let key: String
  /// The revision that pins `key` to immutable content.
  let revision: Revision

  /// A stable SQLite key across processes, including the exact revision.
  ///
  /// The location is encoded as JSON with sorted keys so equal locations always produce
  /// identical bytes.
  ///
  /// - Returns: Deterministic JSON bytes representing the storage, key and revision.
  /// - Throws: An error from `JSONEncoder` if the location cannot be encoded.
  func indexKey() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(self)
  }

  /// Whether the storage namespace, key and version token (when present) are nonempty.
  ///
  /// This checks structural validity only and does not confirm that the object exists. An
  /// `.immutableKey` revision has no additional token to validate.
  var isValid: Bool {
    guard !storage.isEmpty, !key.isEmpty else { return false }
    if case .version(let value) = revision { return !value.isEmpty }
    return true
  }
}

/// Identifies the exact bytes and length of an immutable object, not its filename.
struct ArtifactBlob: Codable, Hashable, Sendable {
  /// The pinned storage address of the object.
  let location: ArtifactLocation
  /// The whole-object digest computed over the stored bytes.
  let digest: ArtifactDigest
  /// Exact object length in bytes. An empty object has a count of zero.
  let byteCount: UInt64

  /// Whether the location and digest are structurally valid.
  ///
  /// A zero byte count is allowed, and this check does not compare the length with storage
  /// metadata.
  var isValid: Bool {
    location.isValid && digest.isValid
  }
}

/// Identifies the fingerprint representation and comparison semantics.
struct FingerprintProfile: Codable, Hashable, Sendable {
  /// Format identifier understood by the fingerprint engine, such as `fasta`.
  let format: String
  /// Comparison mode identifier, such as `structural` or `order-independent`.
  let algorithm: String
  /// Version of the fingerprint file schema produced and consumed with this profile.
  let schemaVersion: UInt32

  /// Whether the required fields are present and the schema version is positive.
  ///
  /// Engine support for a specific format and mode is checked separately.
  var isValid: Bool {
    !format.isEmpty && !algorithm.isEmpty && schemaVersion > 0
  }
}

/// A preserved fingerprint file, bound to the artifact's immutable byte identity.
struct FingerprintReference: Codable, Hashable, Sendable {
  /// The exact digest of the artifact described by this reference.
  let artifactDigest: ArtifactDigest
  /// The immutable blob holding the published fingerprint file.
  let blob: ArtifactBlob
  /// The format, comparison mode and schema version of the fingerprint file.
  let profile: FingerprintProfile

  /// Whether the target digest, reference blob and profile are all structurally valid.
  ///
  /// Callers additionally enforce that `artifactDigest` matches the registration's blob digest.
  var isValid: Bool {
    artifactDigest.isValid && blob.isValid && profile.isValid
  }
}

/// Registers an already published immutable object. Original names are descriptive only.
struct ArtifactRegistration: Codable, Equatable, Sendable {
  /// The pinned address, exact byte digest and length of the registered object.
  let blob: ArtifactBlob
  /// The original filename, kept for description. It does not participate in identity or lookup.
  let originalName: String?
  /// An optional expected whole-object checksum captured from the storage provider at import.
  ///
  /// When its algorithm matches the blob digest algorithm, it must agree with the blob digest.
  let storageChecksum: ArtifactDigest?
  /// An optional fingerprint reference initially bound to this artifact.
  let fingerprint: FingerprintReference?

  /// Whether the registration satisfies every structural and binding invariant.
  ///
  /// A registration is valid when its blob is valid, any storage checksum is valid and does
  /// not contradict a same-algorithm blob digest, and any fingerprint is valid and targets the
  /// blob digest.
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
  /// The provider checksum matched the expected value.
  case matched(ArtifactDigest)
  /// No comparable whole-object checksum was available from the provider or registration.
  case unavailable
  /// A comparable checksum disagreed with the expected digest.
  ///
  /// The associated values are the expected and observed whole-object digests.
  case mismatched(expected: ArtifactDigest, actual: ArtifactDigest)
}

/// Evidence justifying quarantine of the registered artifact.
enum ArtifactInvalidation: Codable, Equatable, Sendable {
  /// A comparable storage checksum disagreed with the expected digest.
  ///
  /// The associated values are the expected and observed checksums. This quarantine applies to
  /// every registration sharing the pinned location.
  case checksumMismatch(expected: ArtifactDigest, actual: ArtifactDigest)
  /// A fingerprint comparison against the registration's reference found a compatible mismatch.
  ///
  /// The associated job identifies the verification attempt and `detail` describes the
  /// differing roots. This quarantine applies only to the registration whose reference was
  /// checked.
  case fingerprintMismatch(job: FingerprintJobID, detail: String)
  /// An operator explicitly quarantined the registration for the given reason.
  case manual(reason: String)
}

/// Integrity is deliberately independent of any verification job state.
enum ArtifactIntegrity: Codable, Equatable, Sendable {
  /// No successful verification has established trust for this registration.
  case unverified
  /// The registration's reference matched during the identified fingerprint job.
  ///
  /// The timestamp records when that verification evidence was committed.
  case verified(job: FingerprintJobID, timestamp: Date)
  /// The registration was quarantined by the associated evidence.
  ///
  /// The timestamp records when quarantine was committed. The first invalidation reason is
  /// preserved across later invalidation attempts.
  case invalidated(ArtifactInvalidation, timestamp: Date)

  /// Whether this registration has been quarantined.
  var isInvalidated: Bool {
    if case .invalidated = self { return true }
    return false
  }
}

/// An append-only observation about a registration. A failed transfer is not proof of corruption.
///
/// Each timestamp records when the observation was committed.
enum ArtifactObservation: Codable, Equatable, Sendable {
  /// The metadata checksum gate ran and produced the associated verification result.
  case checksum(ChecksumVerification, timestamp: Date)
  /// An artifact fetch failed exact transfer verification.
  ///
  /// This records an operational failure without implying the stored object is corrupt.
  case transferRejected(timestamp: Date)
  /// A fingerprint reference was attached to the registration.
  case referenceAttached(timestamp: Date)
  /// The registration was quarantined with the associated invalidation evidence.
  case invalidated(ArtifactInvalidation, timestamp: Date)
}

/// A catalog snapshot for inspection. Consumers cannot change the catalog by editing this value.
struct ArtifactRecord: Codable, Equatable, Sendable {
  /// The logical identity of the registration.
  let id: ArtifactID
  /// The immutable byte identity and descriptive metadata supplied at registration.
  let registration: ArtifactRegistration
  /// When the registration was committed to the catalog.
  let registeredAt: Date
  /// The currently attached fingerprint reference, if one has been bound.
  var fingerprint: FingerprintReference?
  /// The registration's current integrity state.
  var integrity: ArtifactIntegrity = .unverified
  /// Append-only evidence history for the registration.
  ///
  /// Inspection populates this history. Records loaded for an operation may leave it empty.
  var observations: [ArtifactObservation] = []

  /// The address and exact content identity needed to resolve this registration.
  var handle: ArtifactHandle {
    ArtifactHandle(id: id, blob: registration.blob)
  }
}

/// Resolved reference, not a promise that the content is currently trustworthy.
///
/// A handle pins the location, digest and length to read, but does not prove that the bytes
/// at that location are intact or that earlier verification evidence still applies.
struct ArtifactHandle: Codable, Equatable, Sendable {
  /// The logical identity of the resolved registration.
  let id: ArtifactID
  /// The exact pinned location, digest and byte count to read.
  let blob: ArtifactBlob
}

/// Errors thrown by artifact catalog operations and repository invariant checks.
enum ArtifactCatalogError: Error, Equatable, Sendable {
  /// The registration is structurally invalid, or its pinned location has been retired from the
  /// reuse index.
  case invalidRegistration
  /// A fingerprint reference is structurally invalid, malformed, or not bound to the artifact's
  /// exact digest or profile.
  case invalidReference
  /// The fingerprint format, comparison mode or schema version is not supported by the engine.
  case unsupportedProfile
  /// A conflicting fingerprint job is active for the artifact, or a reference cannot be
  /// attached while a job is unfinished.
  case generationInProgress(ArtifactID)
  /// No registration exists with the given identifier.
  case unknownArtifact(ArtifactID)
  /// The registration is quarantined and cannot be used for the requested operation.
  case invalidated(ArtifactID)
  /// Verification was requested for an artifact with no attached fingerprint reference.
  case missingReference(ArtifactID)
  /// A first fingerprint reference was requested or attached for an artifact that already has
  /// one.
  case referenceAlreadyAttached(ArtifactID)
  /// Storage returned metadata or a receipt for a different location than the pinned one
  /// requested.
  case storageLocationMismatch
  /// The storage provider supplied a checksum that is not a structurally valid digest.
  case invalidStorageChecksum
  /// A comparable metadata checksum disagreed with the expected checksum.
  ///
  /// The mismatch evidence is recorded and the registration is quarantined before the operation
  /// stops, so no fingerprint job starts.
  case checksumMismatch(ArtifactID)
  /// A staged artifact download failed exact digest, length, file type or expected checksum
  /// verification.
  ///
  /// The failed transfer is recorded without invalidating the registration.
  case transferMismatch
  /// A staged fingerprint reference download failed exact transfer verification.
  ///
  /// This indicates an unreadable reference input, not evidence of an artifact mismatch.
  case referenceTransferMismatch
  /// No fingerprint job exists with the given identifier.
  case unknownJob(FingerprintJobID)
  /// The fingerprint job is already terminal, so the requested transition cannot apply.
  case jobAlreadyFinished(FingerprintJobID)
  /// A claim was attempted for a fingerprint job that was not queued.
  case jobNotQueued(FingerprintJobID)
  /// The job envelope or worker claim no longer matches the stored job.
  ///
  /// This happens after cancellation, invalidation or recovery revokes the execution.
  case jobSuperseded(FingerprintJobID)
  /// The SQLite catalog uses a schema version this binary cannot open.
  ///
  /// The associated value is the observed `user_version`, or `-1` when it could not be read.
  case unsupportedCatalogVersion(Int)
  /// Stored catalog rows violate invariants, or an operation attempted an impossible state
  /// transition.
  case invalidCatalogState
}
