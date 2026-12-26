import Foundation
import GRDB

/// GRDB serializes access to the connection and wraps writes in immediate transactions.
/// All invariant checks run inside the same write as the changes they guard.
struct SQLiteArtifactRepository: ArtifactRepository {
  let queue: DatabaseQueue
  private let encoder = JSONEncoder()
  private let decoder = JSONDecoder()

  init(path: String) throws {
    var configuration = Configuration()
    configuration.busyMode = .timeout(5)
    queue = try DatabaseQueue(path: path, configuration: configuration)
    try queue.write { try $0.migrate() }
  }

  func encode(_ value: some Encodable) throws -> Data {
    try encoder.encode(value)
  }

  func decode<Value: Decodable>(_ data: Data?) throws -> Value {
    guard let data else { throw ArtifactCatalogError.invalidCatalogState }
    return try decoder.decode(Value.self, from: data)
  }

  func register(_ registration: ArtifactRegistration) async throws -> ArtifactID {
    let id = ArtifactID()
    try await queue.write { database in
      try insert(registration, id: id, in: database)
    }
    return id
  }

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
    if let reference = registration.fingerprint {
      try insertReference(reference, for: id, in: database)
    }
  }

  func lookup(digest: ArtifactDigest) async throws -> [ArtifactID] {
    guard digest.isValid else { return [] }
    return try await queue.read { database in
      try Data.fetchAll(
        database, sql: "SELECT id FROM artifacts WHERE algorithm = ? AND digest = ? ORDER BY rowid",
        arguments: [Data(digest.algorithm.utf8), digest.bytes]
      ).map { try decode($0) }
    }
  }

  func artifact(_ id: ArtifactID) async throws -> ArtifactRecord {
    try await queue.read { try artifact(id, in: $0) }
  }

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

  func inspect(_ id: ArtifactID) async throws -> ArtifactRecord {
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

  func usable(_ id: ArtifactID, in database: Database) throws -> ArtifactRecord {
    let record = try artifact(id, in: database)
    guard !record.integrity.isInvalidated else { throw ArtifactCatalogError.invalidated(id) }
    return record
  }

  func attachFingerprint(_ reference: FingerprintReference, to id: ArtifactID) async throws {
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

  private func insertReference(
    _ reference: FingerprintReference, for id: ArtifactID, in database: Database
  ) throws {
    try database.execute(
      sql: "INSERT INTO fingerprint_references(artifact_id, reference) VALUES (?, ?)",
      arguments: [encode(id), encode(reference)]
    )
  }

  private func observe(
    _ evidence: ArtifactObservation, for id: ArtifactID, in database: Database
  ) throws {
    try database.execute(
      sql: "INSERT INTO observations(artifact_id, evidence) VALUES (?, ?)",
      arguments: [encode(id), encode(evidence)]
    )
  }

  func recordTransferRejection(_ id: ArtifactID) async throws {
    try await queue.write { database in
      try observe(.transferRejected(timestamp: Date()), for: id, in: database)
    }
  }

  func recordChecksum(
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

  func invalidate(_ id: ArtifactID, reason: ArtifactInvalidation) async throws {
    try await queue.write { database in
      guard try !artifact(id, in: database).integrity.isInvalidated else { return }
      try quarantine(id, reason: reason, at: Date(), in: database)
    }
  }

  func setIntegrity(
    _ integrity: ArtifactIntegrity, for id: ArtifactID, in database: Database
  ) throws {
    try database.execute(
      sql: "UPDATE artifacts SET integrity = ? WHERE id = ?",
      arguments: [encode(integrity), encode(id)])
  }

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
