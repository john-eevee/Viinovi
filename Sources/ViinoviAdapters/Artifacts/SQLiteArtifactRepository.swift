import Foundation
import GRDB
import ViinoviCore

/// SQLite-backed catalog storage for registrations, references, observations and integrity.
/// GRDB serializes connection access and writes wrap invariant checks in immediate transactions.
/// Reads return persisted snapshots and never mutate the catalog.
package struct SQLiteArtifactRepository: UploadRepository {
  /// Serialized GRDB queue used for every catalog read and write.
  let queue: DatabaseQueue
  let owner: String
  package static let defaultEventRetentionSeconds = 7 * 86400
  let eventRetentionSeconds: Int

  package func scoped(to owner: String) -> Self {
    Self(queue: queue, owner: owner, eventRetentionSeconds: eventRetentionSeconds)
  }

  private init(queue: DatabaseQueue, owner: String, eventRetentionSeconds: Int) {
    self.queue = queue
    self.owner = owner
    self.eventRetentionSeconds = eventRetentionSeconds
  }
  /// JSON encoder for persisted catalog values.
  private let encoder = JSONEncoder()
  /// JSON decoder for persisted catalog values and observation evidence.
  private let decoder = JSONDecoder()

  /// Opens or creates the SQLite catalog and applies pending migrations.
  /// Uses a five-second busy timeout; migration runs in one write transaction.
  /// - Parameter path: The SQLite database path, or `:memory:` for an in-memory catalog.
  /// - Throws: `ArtifactCatalogError.unsupportedCatalogVersion(_:)`, plus database and
  ///   migration errors.
  package init(
    path: String, legacyOwner: String = "", eventRetentionSeconds: Int? = nil
  ) throws {
    owner = legacyOwner
    self.eventRetentionSeconds = eventRetentionSeconds ?? Self.defaultEventRetentionSeconds
    var configuration = Configuration()
    configuration.busyMode = .timeout(5)
    queue = try DatabaseQueue(path: path, configuration: configuration)
    try queue.write { try $0.migrate(legacyOwner: legacyOwner) }
  }

  /// Encodes a catalog value as JSON for persistence.
  /// - Parameter value: The value to encode.
  /// - Returns: The UTF-8 JSON representation of `value`.
  /// - Throws: An error from `JSONEncoder` when encoding fails.
  func encode(_ value: some Encodable) throws -> Data {
    try encoder.encode(value)
  }

  /// Decodes persisted JSON, rejecting missing data as invalid catalog state.
  /// - Parameter data: JSON bytes from a column, or `nil` for a missing value or SQL `NULL`.
  /// - Returns: The decoded value.
  /// - Throws: `ArtifactCatalogError.invalidCatalogState` for `nil`, or decoding errors.
  func decode<Value: Decodable>(_ data: Data?) throws -> Value {
    guard let data else { throw ArtifactCatalogError.invalidCatalogState }
    return try decoder.decode(Value.self, from: data)
  }

  /// Allocates a logical identifier and persists the registration atomically.
  /// The artifact starts `.unverified`; an initial fingerprint is stored without establishing
  /// trust, and the pinned location must not be retired from reuse.
  /// - Parameter registration: The registration to validate and persist.
  /// - Returns: The newly allocated logical artifact identifier.
  /// - Throws: `ArtifactCatalogError.invalidRegistration` when invalid or the location is
  ///   retired, plus persistence and encoding errors.
  package func register(_ registration: ArtifactRegistration) async throws -> ArtifactID {
    let id = ArtifactID()
    try await queue.write { database in
      try insert(registration, id: id, in: database)
    }
    return id
  }

  /// Validates and inserts a registration under the supplied identifier.
  /// Rejects invalid registrations and retired locations, writing `.unverified` integrity and
  /// any initial fingerprint reference. Callers must hold a write transaction.
  /// - Parameters:
  ///   - registration: The registration to validate and persist.
  ///   - id: The logical identifier for the new artifact row.
  ///   - database: The connection inside an active write transaction.
  /// - Throws: `ArtifactCatalogError.invalidRegistration`, database or encoding errors.
  func insert(
    _ registration: ArtifactRegistration, id: ArtifactID, in database: Database
  ) throws {
    guard registration.isValid else { throw ArtifactCatalogError.invalidRegistration }
    let digest = registration.blob.digest
    let location = try registration.blob.location.indexKey()
    guard try !isRedundant(location, in: database) else {
      throw ArtifactCatalogError.invalidRegistration
    }
    try database.execute(
      sql: """
        INSERT INTO artifacts (
          id, algorithm, digest, registration, registered_at, integrity, location
        )
        VALUES (?, ?, ?, ?, ?, ?, ?)
        """,
      arguments: [
        encode(id), Data(digest.algorithm.utf8), digest.bytes, encode(registration),
        encode(Date()), encode(ArtifactIntegrity.unverified), location,
      ]
    )
    try database.execute(
      sql: "INSERT OR IGNORE INTO asset_owners(id, owner) VALUES (?, ?)",
      arguments: [encode(id), owner])
    try linkExact(registration, id: id, in: database)
    if let reference = registration.fingerprint {
      try insertReference(reference, for: id, in: database)
    }
  }

  /// Finds artifacts matching the digest algorithm and raw bytes, in insertion order.
  /// Invalidated registrations are included; an invalid digest returns `[]` without reading.
  /// - Parameter digest: The exact digest to look up.
  /// - Returns: Matching logical artifact identifiers in insertion order.
  /// - Throws: Database or decoding errors when stored rows cannot be read.
  package func lookup(digest: ArtifactDigest) async throws -> [ArtifactID] {
    guard digest.isValid else { return [] }
    return try await queue.read { database in
      try Data.fetchAll(
        database, sql: "SELECT id FROM artifacts WHERE algorithm = ? AND digest = ? ORDER BY rowid",
        arguments: [Data(digest.algorithm.utf8), digest.bytes]
      ).map { try decode($0) }
    }
  }

  /// Loads an artifact record without its observation history.
  /// - Parameter id: The logical identifier of the registration to load.
  /// - Returns: The stored record with an empty observation list.
  /// - Throws: `ArtifactCatalogError.unknownArtifact(_:)`, `.invalidCatalogState`,
  ///   database or decoding errors.
  package func artifact(_ id: ArtifactID) async throws -> ArtifactRecord {
    try await queue.read { try artifact(id, in: $0) }
  }

  /// Loads an artifact record inside an existing database connection.
  /// Joins the optional fingerprint reference and validates stored values.
  /// - Parameters:
  ///   - id: The logical identifier of the registration to load.
  ///   - database: The database connection to read from.
  /// - Returns: The stored record with an empty observation list.
  /// - Throws: `ArtifactCatalogError.unknownArtifact(_:)`, `.invalidCatalogState`, database
  ///   or decoding errors.
  func artifact(_ id: ArtifactID, in database: Database) throws -> ArtifactRecord {
    guard
      let row = try Row.fetchOne(
        database,
        sql: """
          SELECT registration, registered_at, reference, integrity
          FROM artifacts LEFT JOIN fingerprint_references ON artifact_id = id
          WHERE id = ?
          """, arguments: [encode(id)]
      )
    else { throw ArtifactCatalogError.unknownArtifact(id) }
    return try artifact(id, from: row)
  }

  /// Builds a validated record from a row with registration, timestamp, reference and integrity.
  /// Enforces valid registration and reference data, a matching reference digest, and any
  /// registration fingerprint matching the attached reference.
  /// - Parameters:
  ///   - id: The logical identifier to place in the returned record.
  ///   - row: A row with `registration`, `registered_at`, `reference` and `integrity` columns.
  /// - Returns: The decoded record with stored integrity and an empty observation list.
  /// - Throws: `ArtifactCatalogError.invalidCatalogState` or decoding errors for missing,
  ///   malformed or inconsistent fields.
  func artifact(_ id: ArtifactID, from row: Row) throws -> ArtifactRecord {
    let registration: ArtifactRegistration = try decode(row["registration"])
    let reference: FingerprintReference? = try (row["reference"] as Data?).map { try decode($0) }
    guard registration.isValid,
      reference.map({ $0.isValid && $0.artifactDigest == registration.blob.digest }) != false,
      registration.fingerprint == nil || registration.fingerprint == reference
    else { throw ArtifactCatalogError.invalidCatalogState }
    return ArtifactRecord(
      id: id, registration: registration, registeredAt: try decode(row["registered_at"]),
      fingerprint: reference, integrity: try decode(row["integrity"])
    )
  }

  /// Loads an artifact and its observation history in commit order inside one read.
  /// Invalidated records remain inspectable.
  /// - Parameter id: The logical identifier of the registration to inspect.
  /// - Returns: The stored record with observations ordered by insertion sequence.
  /// - Throws: `ArtifactCatalogError.unknownArtifact(_:)`, `.invalidCatalogState`,
  ///   database or decoding errors.
  package func inspect(_ id: ArtifactID) async throws -> ArtifactRecord {
    try await queue.read { database in
      var record = try artifact(id, in: database)
      record.observations = try Data.fetchAll(
        database,
        sql: "SELECT evidence FROM observations WHERE artifact_id = ? ORDER BY sequence",
        arguments: [encode(id)]
      ).map { try decode($0) }
      return record
    }
  }

  /// Loads an artifact record and rejects it when it has been quarantined.
  /// - Parameters:
  ///   - id: The logical identifier of the registration to load.
  ///   - database: The database connection to read from.
  /// - Returns: The stored record when its integrity is not `.invalidated`.
  /// - Throws: `ArtifactCatalogError.invalidated(_:)`, `.unknownArtifact(_:)`,
  ///   `.invalidCatalogState`, database or decoding errors.
  func usable(_ id: ArtifactID, in database: Database) throws -> ArtifactRecord {
    let record = try artifact(id, in: database)
    guard try !isDeleting(id, in: database) else { throw ArtifactCatalogError.unavailable(id) }
    guard !record.integrity.isInvalidated else { throw ArtifactCatalogError.invalidated(id) }
    return record
  }

  /// Atomically attaches the first fingerprint reference to a usable registration.
  /// Rejects invalidated registrations and unfinished verification requests; integrity stays
  /// unchanged.
  /// - Parameters:
  ///   - reference: The immutable reference to attach.
  ///   - id: The logical identifier of the registration.
  /// - Throws: `ArtifactCatalogError.invalidated(_:)`, `.generationInProgress(_:)`,
  ///   `.referenceAlreadyAttached(_:)`, `.invalidReference`, `.unknownArtifact(_:)`,
  ///   `.invalidCatalogState`, database or encoding errors.
  package func attachFingerprint(
    _ reference: FingerprintReference, to id: ArtifactID
  ) async throws {
    try await queue.write { database in
      let record = try usable(id, in: database)
      if try Bool.fetchOne(
        database,
        sql: """
          SELECT EXISTS(SELECT 1 FROM verification_requests
          WHERE artifact_id = ? AND finished_at IS NULL)
          """,
        arguments: [encode(id)]
      ) == true {
        throw ArtifactCatalogError.generationInProgress(id)
      }
      try attach(reference, to: record, in: database)
    }
  }

  /// Inserts a validated fingerprint reference and appends `.referenceAttached` evidence.
  /// The record must lack a reference, and the reference must be valid and bound to its blob
  /// digest. Must run inside a write transaction.
  /// - Parameters:
  ///   - reference: The reference to bind.
  ///   - record: The usable registration snapshot receiving the reference.
  ///   - database: The connection inside an active write transaction.
  /// - Throws: `ArtifactCatalogError.referenceAlreadyAttached(_:)`, `.invalidReference`,
  ///   database or encoding errors.
  func attach(
    _ reference: FingerprintReference, to record: ArtifactRecord, in database: Database
  ) throws {
    let id = record.id
    guard record.fingerprint == nil else {
      throw ArtifactCatalogError.referenceAlreadyAttached(id)
    }
    guard reference.isValid, reference.artifactDigest == record.registration.blob.digest else {
      throw ArtifactCatalogError.invalidReference
    }
    try insertReference(reference, for: id, in: database)
    try observe(.referenceAttached(timestamp: Date()), for: id, in: database)
  }

  /// Stores a fingerprint reference row for an artifact.
  /// The primary key makes attachment one-time and the trigger rejects updates.
  /// - Parameters:
  ///   - reference: The reference to persist.
  ///   - id: The artifact that owns the reference.
  ///   - database: The connection inside an active write transaction.
  /// - Throws: Database or encoding errors.
  private func insertReference(
    _ reference: FingerprintReference, for id: ArtifactID, in database: Database
  ) throws {
    try database.execute(
      sql: "INSERT INTO fingerprint_references(artifact_id, reference) VALUES (?, ?)",
      arguments: [encode(id), encode(reference)]
    )
  }

  /// Appends an observation to an artifact's history using SQLite-assigned sequence order.
  /// - Parameters:
  ///   - evidence: The evidence to append.
  ///   - id: The artifact that owns the observation.
  ///   - database: The connection inside an active write transaction.
  /// - Throws: Database or encoding errors.
  private func observe(
    _ evidence: ArtifactObservation, for id: ArtifactID, in database: Database
  ) throws {
    try database.execute(
      sql: "INSERT INTO observations(artifact_id, evidence) VALUES (?, ?)",
      arguments: [encode(id), encode(evidence)]
    )
  }

  /// Appends `.transferRejected` evidence without changing integrity.
  /// Records an operational failure without quarantining the registration.
  /// - Parameter id: The artifact whose transfer failed.
  /// - Throws: Database or encoding errors.
  package func recordTransferRejection(_ id: ArtifactID) async throws {
    try await queue.write { database in
      try observe(.transferRejected(timestamp: Date()), for: id, in: database)
    }
  }

  /// Records checksum evidence, quarantines on mismatch and optionally requests a job.
  /// Loads a usable registration and appends `.checksum` evidence. A mismatch quarantines
  /// registrations sharing the pinned location and returns `nil`; otherwise the request is
  /// committed through `requestFingerprint(_:for:at:in:)`, reusing or creating a job.
  /// - Parameters:
  ///   - result: The checksum verification evidence to record.
  ///   - id: The logical identifier of the registration.
  ///   - request: An optional generate or verify request to commit with the evidence.
  /// - Returns: `nil` on mismatch or no request; otherwise the existing or new submission.
  /// - Throws: `ArtifactCatalogError.invalidated(_:)`, `.referenceAlreadyAttached(_:)`,
  ///   `.missingReference(_:)`, `.generationInProgress(_:)`, `.unknownArtifact(_:)`,
  ///   `.invalidCatalogState`, database or encoding errors.
  package func recordChecksum(
    _ result: ChecksumVerification, for id: ArtifactID, request: FingerprintRequest?
  ) async throws -> FingerprintSubmission? {
    try await queue.write { database in
      let record = try usable(id, in: database)
      let now = Date()
      try observe(.checksum(result, timestamp: now), for: id, in: database)
      if case .mismatched(let expected, let actual) = result {
        try quarantine(
          id, reason: .checksumMismatch(expected: expected, actual: actual), at: now, in: database)
        return nil
      }
      guard let request else { return nil }
      return try requestFingerprint(request, for: record, at: now, in: database)
    }
  }

  /// Quarantines a registration unless already invalidated, preserving the first reason.
  /// Checksum and manual reasons retire the pinned location and invalidate every registration
  /// sharing it; a fingerprint mismatch invalidates only `id`.
  /// - Parameters:
  ///   - id: The logical identifier of the registration to quarantine.
  ///   - reason: The evidence justifying quarantine.
  /// - Throws: `ArtifactCatalogError.unknownArtifact(_:)`, `.invalidCatalogState`,
  ///   database or encoding errors.
  package func invalidate(_ id: ArtifactID, reason: ArtifactInvalidation) async throws {
    try await queue.write { database in
      guard try !artifact(id, in: database).integrity.isInvalidated else { return }
      try quarantine(id, reason: reason, at: Date(), in: database)
    }
  }

  /// Updates the stored integrity value without existence or state-transition checks.
  /// Callers must enforce catalog invariants inside the write transaction.
  /// - Parameters:
  ///   - integrity: The new integrity state to persist.
  ///   - id: The logical identifier of the artifact to update.
  ///   - database: The connection inside an active write transaction.
  /// - Throws: Database or encoding errors.
  func setIntegrity(
    _ integrity: ArtifactIntegrity, for id: ArtifactID, in database: Database
  ) throws {
    try database.execute(
      sql: "UPDATE artifacts SET integrity = ? WHERE id = ?",
      arguments: [encode(integrity), encode(id)])
  }

  /// Applies quarantine evidence inside an existing write transaction.
  /// A `.fingerprintMismatch` invalidates only `id`. Checksum and manual reasons retire the
  /// pinned location from verified-blob reuse and invalidate every non-invalidated registration
  /// sharing it.
  /// - Parameters:
  ///   - id: The logical identifier of the registration to quarantine.
  ///   - reason: The evidence justifying quarantine.
  ///   - now: The timestamp recorded on every invalidation and superseded job.
  ///   - database: The connection inside an active write transaction.
  /// - Throws: `ArtifactCatalogError.unknownArtifact(_:)`, `.invalidCatalogState`,
  ///   database or encoding errors.
  func quarantine(
    _ id: ArtifactID, reason: ArtifactInvalidation, at now: Date, in database: Database
  ) throws {
    if case .fingerprintMismatch = reason {
      try invalidateRegistration(id, reason: reason, at: now, in: database)
      return
    }
    let location = try artifact(id, in: database).handle.blob.location
    try retire(location, in: database)
    let aliases = try Data.fetchAll(
      database, sql: "SELECT id FROM artifacts WHERE location = ?", arguments: [location.indexKey()]
    )
    for alias in aliases {
      let target: ArtifactID = try decode(alias)
      guard try !artifact(target, in: database).integrity.isInvalidated else { continue }
      try invalidateRegistration(target, reason: reason, at: now, in: database)
    }
  }

  /// Marks one registration invalidated, appends evidence and supersedes its active jobs.
  /// Persists `.invalidated(reason, timestamp:)` and `.invalidated` evidence, then finishes
  /// unfinished verification requests as `.superseded` and clears any claim.
  /// - Parameters:
  ///   - id: The logical identifier of the registration to invalidate.
  ///   - reason: The invalidation evidence to persist.
  ///   - now: The timestamp recorded on integrity, observation and superseded jobs.
  ///   - database: The connection inside an active write transaction.
  /// - Throws: Database or encoding errors.
  private func invalidateRegistration(
    _ id: ArtifactID, reason: ArtifactInvalidation, at now: Date, in database: Database
  ) throws {
    try setIntegrity(.invalidated(reason, timestamp: now), for: id, in: database)
    try observe(.invalidated(reason, timestamp: now), for: id, in: database)
    try database.execute(
      sql: """
        UPDATE verification_requests SET claim = NULL, outcome = ?, finished_at = ?
        WHERE artifact_id = ? AND finished_at IS NULL
        """, arguments: [encode(FingerprintJobStatus.superseded), encode(now), encode(id)]
    )
  }
}
