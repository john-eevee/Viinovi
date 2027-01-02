import Foundation
import GRDB
import ViinoviCore

/// Persistence for verified-blob reuse, upload publication and redundant-version cleanup.
///
/// The `verified_blobs` table indexes one canonical, already verified object per storage
/// namespace, digest algorithm and raw digest. The `redundant_versions` table queues uploaded
/// versions that lost a concurrent canonical comparison for later deletion.
extension SQLiteArtifactRepository {
  /// Loads the canonical verified blob matching an upload request inside a read transaction.
  ///
  /// The lookup is scoped to the storage namespace, digest algorithm and raw digest bytes.
  /// A conflicting stored byte count is rejected rather than treated as a cache miss.
  ///
  /// - Parameters:
  ///   - upload: The expected upload identity whose digest and byte count identify the blob.
  ///   - storage: The storage namespace identifier the blob must belong to.
  /// - Returns: A registration bound to the stored canonical location, or `nil` when no
  ///   verified blob exists for the identity.
  /// - Throws: `S3Error.uploadMismatch` when the stored byte count conflicts with `upload`,
  ///   `ArtifactCatalogError.invalidCatalogState` when the stored location belongs to another
  ///   storage namespace, plus database or decoding errors.
  package func canonical(
    _ upload: ArtifactUpload, storage: String
  ) async throws -> ArtifactRegistration? {
    try await queue.read { try canonical(upload, storage: storage, in: $0) }
  }

  /// Loads the canonical verified blob matching an upload request within a database connection.
  ///
  /// Builds a registration that reuses the stored location while taking the original filename
  /// from the request. The provider checksum flag determines whether the digest is reported as
  /// the registration's storage checksum; no fingerprint is attached.
  ///
  /// - Parameters:
  ///   - upload: The expected upload identity whose digest and byte count identify the blob.
  ///   - storage: The storage namespace identifier the blob must belong to.
  ///   - database: The database connection to read from.
  /// - Returns: A registration bound to the stored canonical location, or `nil` when no
  ///   verified blob exists for the identity.
  /// - Throws: `S3Error.uploadMismatch` when the stored byte count conflicts with `upload`,
  ///   `ArtifactCatalogError.invalidCatalogState` when the stored location belongs to another
  ///   storage namespace, plus database or decoding errors.
  private func canonical(
    _ upload: ArtifactUpload, storage: String, in database: Database
  ) throws -> ArtifactRegistration? {
    let digest = upload.digest
    guard
      let row = try Row.fetchOne(
        database,
        sql: """
          SELECT location, byte_count, has_checksum FROM verified_blobs
          WHERE storage = ? AND algorithm = ? AND digest = ?
          """,
        arguments: [storage, digest.algorithm, digest.bytes]
      )
    else { return nil }
    guard (row["byte_count"] as Int64) == Int64(upload.byteCount) else {
      throw S3Error.uploadMismatch
    }
    let location: ArtifactLocation = try decode(row["location"])
    guard location.storage == storage else { throw ArtifactCatalogError.invalidCatalogState }
    return ArtifactRegistration(
      blob: ArtifactBlob(location: location, digest: digest, byteCount: upload.byteCount),
      originalName: upload.originalName,
      storageChecksum: (row["has_checksum"] as Bool) ? digest : nil, fingerprint: nil
    )
  }

  /// Removes a location from the verified-blob reuse index in a write transaction.
  ///
  /// The stored object and existing artifact registrations are left untouched. The location is
  /// identified by its deterministic index key, so only the exact pinned revision is retired.
  ///
  /// - Parameter location: The pinned location to remove from reusable canonical blobs.
  /// - Throws: Encoding or database errors.
  package func retire(_ location: ArtifactLocation) async throws {
    try await queue.write { try retire(location, in: $0) }
  }

  /// Removes a location from the verified-blob reuse index within a database connection.
  ///
  /// Callers must hold a write transaction when this change must be atomic with other catalog
  /// updates, as quarantine does. Retiring a location that is not indexed is a no-op.
  ///
  /// - Parameters:
  ///   - location: The pinned location to remove from reusable canonical blobs.
  ///   - database: The database connection inside the caller's write transaction.
  /// - Throws: Encoding or database errors.
  func retire(_ location: ArtifactLocation, in database: Database) throws {
    try database.execute(
      sql: "DELETE FROM verified_blobs WHERE location = ?", arguments: [location.indexKey()])
  }

  /// Registers a new artifact alias for a reusable canonical blob in a write transaction.
  ///
  /// Verifies under the write lock that the candidate location is still in the reuse index,
  /// because quarantine or a competing replacement may have retired it while the pinned HEAD
  /// check was in flight. On success it inserts the registration under `id` and converts the
  /// upload reservation into a published link to the same identifier, so retries return the
  /// original artifact ID.
  ///
  /// - Parameters:
  ///   - candidate: The canonical registration to bind to the new logical identifier.
  ///   - id: The logical artifact identifier and original upload reservation identifier.
  /// - Returns: `true` when the alias was committed, or `false` when the canonical blob was
  ///   retired and the caller must fall back to a normal upload.
  /// - Throws: Persistence, encoding or registration validation errors.
  package func reuse(_ candidate: ArtifactRegistration, id: ArtifactID) async throws -> Bool {
    try await queue.write { database in
      // Quarantine or replacement may have won while the pinned HEAD was in flight.
      guard
        try Bool.fetchOne(
          database, sql: "SELECT EXISTS(SELECT 1 FROM verified_blobs WHERE location = ?)",
          arguments: [candidate.blob.location.indexKey()]
        ) == true
      else { return false }
      try insert(candidate, id: id, in: database)
      try database.execute(
        sql: "INSERT INTO artifact_uploads(id, artifact_id) VALUES (?, ?)",
        arguments: [encode(id), encode(id)]
      )
      return true
    }
  }

  /// Publishes a verified upload under its reservation identifier in a write transaction.
  ///
  /// Returns `true` when the reservation is already published or when publication commits. The
  /// first committed version becomes or remains the canonical verified blob for its storage
  /// namespace, digest algorithm and raw digest. If another version is already canonical, the
  /// newly verified location is queued for redundant-version cleanup unless an artifact already
  /// references it, and the new registration is bound to the canonical location. A different
  /// canonical version than `candidate` is rejected so the caller can requery storage outside
  /// the write lock and retry.
  ///
  /// - Parameters:
  ///   - verified: The newly verified registration for the pending upload.
  ///   - id: The reservation and future artifact identifier.
  ///   - candidate: The canonical registration the caller observed for this request, or `nil`
  ///     when none existed.
  /// - Returns: `true` when publication or an earlier publication is complete, or `false` only
  ///   when the caller must recheck a different canonical version.
  /// - Throws: `S3Error.uploadMismatch` when the verified blob conflicts with the pending
  ///   request identity or storage namespace, `ArtifactCatalogError.invalidCatalogState` for a
  ///   corrupt stored location, plus persistence, encoding or registration validation errors.
  package func publish(
    _ verified: ArtifactRegistration, id: ArtifactID, candidate: ArtifactRegistration?
  ) async throws -> Bool {
    try await queue.write { database in
      guard let pending = try pending(id, in: database) else { return true }
      let blob = verified.blob
      guard blob.digest == pending.request.digest, blob.byteCount == pending.request.byteCount,
        blob.location.storage == pending.storage
      else { throw S3Error.uploadMismatch }
      let current = try canonical(pending.request, storage: pending.storage, in: database)
      guard current == candidate else { return false }
      let key = try blob.location.indexKey()
      if let current {
        if current.blob.location != blob.location {
          try database.execute(
            sql: """
              INSERT INTO redundant_versions(location, storage)
              SELECT ?, ? WHERE NOT EXISTS (SELECT 1 FROM artifacts WHERE location = ?)
              """, arguments: [key, pending.storage, key]
          )
        }
      } else {
        try database.execute(
          sql: """
            INSERT INTO verified_blobs (
              storage, algorithm, digest, byte_count, location, has_checksum
            )
            VALUES (?, ?, ?, ?, ?, ?)
            """,
          arguments: [
            pending.storage, blob.digest.algorithm, blob.digest.bytes, Int64(blob.byteCount),
            key, verified.storageChecksum != nil,
          ]
        )
      }
      try insert(current ?? verified, id: id, in: database)
      try database.execute(
        sql: "UPDATE artifact_uploads SET artifact_id = id, request = NULL WHERE id = ?",
        arguments: [encode(id)]
      )
      return true
    }
  }

  /// Whether a pinned location is queued for redundant-version cleanup.
  ///
  /// Callers use this check before inserting a registration so an unreferenced location awaiting
  /// deletion cannot be registered as a new artifact.
  ///
  /// - Parameters:
  ///   - key: The deterministic `ArtifactLocation.indexKey()` bytes of the pinned location.
  ///   - database: The database connection to query.
  /// - Returns: `true` when the location is present in the redundant-version cleanup queue.
  /// - Throws: Database errors.
  func isRedundant(_ key: Data, in database: Database) throws -> Bool {
    try Bool.fetchOne(
      database, sql: "SELECT EXISTS(SELECT 1 FROM redundant_versions WHERE location = ?)",
      arguments: [key]
    ) == true
  }

  /// Lists redundant versions to delete for a storage namespace in a read transaction.
  ///
  /// Entries already referenced by an artifact are filtered out, so cleanup never deletes an
  /// object that has become live again.
  ///
  /// - Parameter storage: The storage namespace identifier to inspect.
  /// - Returns: Pinned locations queued for cleanup that are not referenced by any artifact.
  /// - Throws: Database or decoding errors.
  package func redundantVersions(storage: String) async throws -> [ArtifactLocation] {
    try await queue.read { database in
      try Data.fetchAll(
        database,
        sql: """
          SELECT location FROM redundant_versions AS r WHERE storage = ?
          AND NOT EXISTS (
            SELECT 1 FROM artifacts a JOIN asset_owners o ON o.id = a.id
            WHERE a.location = r.location AND o.expired = 0
          )
          """, arguments: [storage]
      ).map { try decode($0) }
    }
  }

  /// Removes a deleted redundant version from the cleanup queue in a write transaction.
  ///
  /// Called after storage has deleted the pinned object, or when the object no longer needs
  /// cleanup. Deleting an unqueued location is a no-op.
  ///
  /// - Parameter location: The pinned location whose cleanup is complete.
  /// - Throws: Encoding or database errors.
  package func finishCleanup(_ location: ArtifactLocation) async throws {
    try await queue.write { database in
      try database.execute(
        sql:
          """
          UPDATE asset_owners SET removed = 1
          WHERE id IN (SELECT id FROM artifacts WHERE location = ?)
          """,
        arguments: [location.indexKey()])
      try database.execute(
        sql: "DELETE FROM redundant_versions WHERE location = ?", arguments: [location.indexKey()])
    }
  }
}
