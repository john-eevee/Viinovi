import Foundation
import GRDB

extension SQLiteArtifactRepository {
  func canonical(_ upload: ArtifactUpload, storage: String) async throws -> ArtifactRegistration? {
    try await queue.read { try canonical(upload, storage: storage, in: $0) }
  }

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

  func retire(_ location: ArtifactLocation) async throws {
    try await queue.write { try retire(location, in: $0) }
  }

  func retire(_ location: ArtifactLocation, in database: Database) throws {
    try database.execute(
      sql: "DELETE FROM verified_blobs WHERE location = ?", arguments: [location.indexKey()])
  }

  func reuse(_ candidate: ArtifactRegistration, id: ArtifactID) async throws -> Bool {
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

  /// Return false only when the caller must recheck a different canonical version.
  func publish(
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

  func isRedundant(_ key: Data, in database: Database) throws -> Bool {
    try Bool.fetchOne(
      database, sql: "SELECT EXISTS(SELECT 1 FROM redundant_versions WHERE location = ?)",
      arguments: [key]
    ) == true
  }

  func redundantVersions(storage: String) async throws -> [ArtifactLocation] {
    try await queue.read { database in
      try Data.fetchAll(
        database,
        sql: """
          SELECT location FROM redundant_versions AS r WHERE storage = ?
          AND NOT EXISTS (SELECT 1 FROM artifacts WHERE location = r.location)
          """, arguments: [storage]
      ).map { try decode($0) }
    }
  }

  func finishCleanup(_ location: ArtifactLocation) async throws {
    try await queue.write { database in
      try database.execute(
        sql: "DELETE FROM redundant_versions WHERE location = ?", arguments: [location.indexKey()])
    }
  }
}
