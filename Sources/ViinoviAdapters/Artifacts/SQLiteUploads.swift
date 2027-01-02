import Foundation
import GRDB
import ViinoviCore

/// Upload reservation and cleanup persistence for the SQLite artifact repository.
extension SQLiteArtifactRepository {
  /// Inserts a pending upload reservation with a caller-chosen identifier.
  ///
  /// - Parameters:
  ///   - upload: The pending upload state to persist.
  ///   - id: The reservation and future artifact identifier.
  /// - Throws: Persistence errors, including a constraint failure for a duplicate identifier.
  package func reserve(_ upload: PendingUpload, id: ArtifactID) async throws {
    try await queue.write { database in
      try database.execute(
        sql: "INSERT INTO artifact_uploads(id, request) VALUES (?, ?)",
        arguments: [encode(id), encode(upload)]
      )
      try database.execute(
        sql: "INSERT INTO asset_owners(id, owner) VALUES (?, ?)", arguments: [encode(id), owner])
    }
  }

  /// Reads a pending upload reservation asynchronously.
  ///
  /// - Parameter id: The reservation identifier.
  /// - Returns: The pending upload, or `nil` when the reservation has already been published.
  /// - Throws: `UploadError.unknownUpload` when no reservation row exists, or decoding errors.
  package func pending(_ id: ArtifactID) async throws -> PendingUpload? {
    try await queue.read { try pending(id, in: $0) }
  }

  /// Reads a pending upload reservation within an existing database connection.
  ///
  /// A returned `nil` represents a published upload whose request payload was cleared while its
  /// original reservation ID remains the artifact ID. This lets retries after publication
  /// return the original ID, including after a restart.
  ///
  /// - Parameters:
  ///   - id: The reservation identifier.
  ///   - database: The database connection to read from.
  /// - Returns: The decoded pending upload, or `nil` for an already published reservation.
  /// - Throws: `UploadError.unknownUpload` when no reservation row exists, or decoding errors.
  func pending(_ id: ArtifactID, in database: Database) throws -> PendingUpload? {
    guard
      let row = try Row.fetchOne(
        database, sql: "SELECT request FROM artifact_uploads WHERE id = ?", arguments: [encode(id)]
      )
    else { throw UploadError.unknownUpload }
    // A retry after publication returns the original ID, including after restart.
    return try (row["request"] as Data?).map { try decode($0) }
  }

  /// Keep the first assembled revision across restarts and concurrent completions.
  ///
  /// Runs in a write transaction. Returns `nil` when the upload has already been published.
  /// If a location is already pinned, returns that first location without changing the row.
  /// Otherwise stores the supplied assembled location in the multipart session and returns it.
  ///
  /// - Parameters:
  ///   - location: The newly assembled immutable object location.
  ///   - id: The reservation identifier.
  /// - Returns: The first pinned location, or `nil` when the upload is already published.
  /// - Throws: `UploadError.unknownUpload`, `.invalidState` for a non-multipart upload, plus
  ///   persistence errors.
  package func pin(_ location: ArtifactLocation, id: ArtifactID) async throws -> ArtifactLocation? {
    try await queue.write { database in
      guard var upload = try pending(id, in: database) else { return nil }
      guard let session = upload.multipart else { throw UploadError.invalidState }
      if let pinned = session.location { return pinned }
      upload.multipart?.location = location
      try database.execute(
        sql: "UPDATE artifact_uploads SET request = ? WHERE id = ?",
        arguments: [encode(upload), encode(id)]
      )
      return location
    }
  }

  /// Deletes an aborted multipart reservation in a write transaction.
  ///
  /// Only an unpublished multipart reservation with no pinned assembled location can be
  /// removed. A published upload, a single-PUT reservation or an already assembled reservation
  /// is rejected.
  ///
  /// - Parameter id: The reservation identifier.
  /// - Throws: `UploadError.unknownUpload` when no reservation row exists, `.invalidState`
  ///   when the reservation is not an unpublished, unassembled multipart upload, plus
  ///   persistence errors.
  package func removeAborted(_ id: ArtifactID) async throws {
    try await queue.write { database in
      guard let pending = try pending(id, in: database), pending.multipart?.location == nil
      else { throw UploadError.invalidState }
      try database.execute(sql: "DELETE FROM asset_owners WHERE id = ?", arguments: [encode(id)])
      try database.execute(
        sql: "DELETE FROM artifact_uploads WHERE id = ?", arguments: [encode(id)])
    }
  }

}
