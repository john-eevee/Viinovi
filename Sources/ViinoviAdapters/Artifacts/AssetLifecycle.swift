import Foundation
import GRDB
import ViinoviCore

package struct AssetSnapshot: Encodable, Sendable {
  package let record: ArtifactRecord
  package let state: String
  let deleteAfter: Date?
  let storage: String
  package let replacement: UUID?
  package let match: String?
}

package struct AssetUsage: Encodable, Sendable {
  let artifactID: UUID
  let runID: String
  let jobRunID: String?
  let port: String
  let filename: String
  let role: String
  let match: String?
}

extension SQLiteArtifactRepository {
  func isDeleting(_ id: ArtifactID, in database: Database) throws -> Bool {
    try Bool.fetchOne(
      database, sql: "SELECT delete_after IS NOT NULL FROM asset_owners WHERE id = ?",
      arguments: [encode(id)]) == true
  }

  func requireAsset(_ id: ArtifactID, in database: Database, active: Bool = true) throws {
    guard
      try Bool.fetchOne(
        database, sql: "SELECT owner = ? FROM asset_owners WHERE id = ?",
        arguments: [owner, encode(id)]) == true
    else { throw APIError.missing }
    if active, try isDeleting(id, in: database) { throw APIError.conflict }
  }

  package func requireAsset(_ id: ArtifactID) async throws {
    try await queue.read { try requireAsset(id, in: $0) }
  }

  package func scheduleDeletion(
    _ id: ArtifactID, grace: Int, now: Date = Date()
  ) async throws -> Date {
    try await queue.write { database in
      try requireAsset(id, in: database, active: false)
      _ = try artifact(id, in: database)
      let key = try encode(id)
      let query = "SELECT delete_after FROM asset_owners WHERE id = ?"
      if let deadline = try Double.fetchOne(database, sql: query, arguments: [key]) {
        guard deadline > now.timeIntervalSince1970 else { throw APIError.conflict }
        return Date(timeIntervalSince1970: deadline)
      }
      let busy = try Bool.fetchOne(
        database,
        sql: """
          SELECT EXISTS(SELECT 1 FROM verification_requests
                      WHERE artifact_id = ? AND finished_at IS NULL)
          OR EXISTS(SELECT 1 FROM asset_usage u JOIN runs r ON r.id = u.run
                    WHERE u.asset = ? AND r.finished IS NULL)
          """, arguments: [key, key])
      guard busy == false else { throw APIError.conflict }
      let deadline = now.addingTimeInterval(Double(grace))
      try database.execute(
        sql: "UPDATE asset_owners SET delete_after = ? WHERE id = ?",
        arguments: [deadline.timeIntervalSince1970, key])
      return deadline
    }
  }

  package func restore(_ id: ArtifactID, now: Date = Date()) async throws {
    try await queue.write { database in
      try requireAsset(id, in: database, active: false)
      try database.execute(
        sql: """
          UPDATE asset_owners SET delete_after = NULL
          WHERE id = ? AND expired = 0 AND delete_after > ?
          """, arguments: [encode(id), now.timeIntervalSince1970])
      guard database.changesCount == 1 else { throw APIError.conflict }
    }
  }

  package func expireAssets(now: Date = Date()) async throws {
    try await queue.write { database in
      let due = try Data.fetchAll(
        database,
        sql: """
          SELECT id FROM asset_owners WHERE expired = 0 AND delete_after <= ?
          """, arguments: [now.timeIntervalSince1970])
      for key in due {
        let record = try artifact(decode(key), in: database)
        let location = record.handle.blob.location
        try database.execute(
          sql: "UPDATE asset_owners SET expired = 1 WHERE id = ?", arguments: [key])
        let shared = try Bool.fetchOne(
          database,
          sql: """
            SELECT EXISTS(SELECT 1 FROM artifacts a JOIN asset_owners o ON a.id = o.id
                          WHERE a.location = ? AND o.expired = 0)
            """, arguments: [location.indexKey()])
        guard shared == false else { continue }
        try retire(location, in: database)
        try database.execute(
          sql: "INSERT OR IGNORE INTO redundant_versions(location, storage) VALUES (?, ?)",
          arguments: [location.indexKey(), location.storage])
      }
    }
  }

  private func snapshot(
    _ id: ArtifactID, in database: Database, history: Bool
  ) throws -> AssetSnapshot {
    var record = try artifact(id, in: database)
    let key = try encode(id)
    if history {
      record.observations = try Data.fetchAll(
        database,
        sql: """
          SELECT evidence FROM observations WHERE artifact_id = ? ORDER BY sequence
          """, arguments: [key]
      ).map { try decode($0) }
    }
    let row = try Row.fetchOne(
      database,
      sql: """
        SELECT delete_after, expired, removed, EXISTS(
          SELECT 1 FROM artifacts a JOIN asset_owners o ON a.id = o.id
          WHERE a.location = ? AND a.id != ? AND o.expired = 0
        ) AS shared FROM asset_owners WHERE id = ?
        """, arguments: [record.handle.blob.location.indexKey(), key, key])
    guard let row else { throw APIError.missing }
    let deadline = (row["delete_after"] as Double?).map(Date.init(timeIntervalSince1970:))
    let expired = deadline.map { $0 <= Date() } ?? false
    let state = expired ? "deleted" : deadline == nil ? "active" : "pendingDeletion"
    let storage =
      row["removed"] as Bool
      ? "removed"
      : row["shared"] as Bool
        ? "shared"
        : expired ? "awaitingCleanup" : "stored"
    let link =
      expired && !record.integrity.isInvalidated ? try replacement(for: record, in: database) : nil
    return AssetSnapshot(
      record: record, state: state, deleteAfter: deadline, storage: storage,
      replacement: link?.0, match: link?.1)
  }

  /// Preserve a link for each verified returning registration, even if it is later deleted.
  func linkExact(_ record: ArtifactRegistration, id: ArtifactID, in database: Database) throws {
    let blob = record.blob
    let key = try encode(id)
    let rows = try Row.fetchAll(
      database,
      sql: """
        SELECT a.id FROM artifacts a JOIN asset_owners o ON a.id = o.id
        WHERE o.owner = (SELECT owner FROM asset_owners WHERE id = ?)
          AND o.delete_after <= ? AND a.algorithm = ? AND a.digest = ?
        """,
      arguments: [
        key, Date().timeIntervalSince1970, Data(blob.digest.algorithm.utf8), blob.digest.bytes,
      ])
    for row in rows {
      let old = try artifact(decode(row["id"]), in: database)
      guard !old.integrity.isInvalidated, old.handle.blob.byteCount == blob.byteCount else {
        continue
      }
      try database.execute(
        sql: """
          INSERT OR IGNORE INTO asset_links(historical, replacement, kind) VALUES (?, ?, 'exact')
          """, arguments: [encode(old.id), key])
    }
  }

  private func replacement(
    for old: ArtifactRecord, in database: Database
  ) throws -> (UUID, String)? {
    let candidates = try Row.fetchAll(
      database,
      sql: """
        SELECT a.id, l.kind FROM asset_links l JOIN artifacts a ON a.id = l.replacement
        JOIN asset_owners o ON a.id = o.id
        WHERE l.historical = ? AND o.owner = ? AND o.delete_after IS NULL
        ORDER BY l.kind = 'exact' DESC, l.rowid DESC
        """, arguments: [encode(old.id), owner])
    for row in candidates {
      let candidate = try artifact(decode(row["id"]), in: database)
      if !candidate.integrity.isInvalidated { return (candidate.id.rawValue, row["kind"]) }
    }
    return nil
  }

  package func asset(_ id: ArtifactID) async throws -> AssetSnapshot {
    try await queue.read { database in
      try requireAsset(id, in: database, active: false)
      return try snapshot(id, in: database, history: true)
    }
  }

  package func assets(state: String, digest: Data?, page: Page) async throws -> Listing<
    AssetSnapshot
  > {
    let predicate: String
    switch state {
    case "active": predicate = "o.delete_after IS NULL"
    case "pendingDeletion": predicate = "o.delete_after > :now"
    case "deleted": predicate = "o.delete_after <= :now"
    default: throw APIError.invalid
    }
    return try await queue.read { database in
      let rows = try Row.fetchAll(
        database,
        sql: """
          SELECT a.rowid, a.id FROM artifacts a JOIN asset_owners o ON a.id = o.id
          WHERE o.owner = :owner AND a.rowid < :before AND \(predicate)
          AND (:digest IS NULL OR (a.algorithm = :algorithm AND a.digest = :digest))
          ORDER BY a.rowid DESC LIMIT :limit
          """,
        arguments: [
          "owner": owner, "before": page.before, "now": Date().timeIntervalSince1970,
          "digest": digest, "algorithm": Data("sha256".utf8), "limit": page.limit + 1,
        ])
      return try Listing(
        rows.map { row in
          (row["rowid"], try snapshot(decode(row["id"]), in: database, history: false))
        }, page: page)
    }
  }

  package func usage(_ id: ArtifactID, page: Page) async throws -> Listing<AssetUsage> {
    try await queue.read { database in
      try requireAsset(id, in: database, active: false)
      let key = try encode(id)
      let rows = try Row.fetchAll(
        database,
        sql: """
          SELECT u.rowid, u.*, l.kind FROM asset_usage u
          LEFT JOIN asset_links l ON l.historical = u.asset AND l.replacement = ?
          WHERE (u.asset = ? OR l.kind IS NOT NULL) AND u.rowid < ?
          ORDER BY u.rowid DESC LIMIT ?
          """, arguments: [key, key, page.before, page.limit + 1])
      return try Listing(
        rows.map { row in
          let original: ArtifactID = try decode(row["asset"])
          return (
            row["rowid"],
            AssetUsage(
              artifactID: original.rawValue, runID: row["run"],
              jobRunID: row["execution"], port: row["port"], filename: row["name"],
              role: row["role"],
              match: row["kind"])
          )
        }, page: page)
    }
  }

  package func historicalAssets(_ id: ArtifactID, page: Page) async throws -> [(
    Int64, ArtifactRecord
  )] {
    try await queue.read { database in
      try requireAsset(id, in: database)
      let rows = try Row.fetchAll(
        database,
        sql: """
          SELECT a.rowid, a.id FROM artifacts a JOIN asset_owners o ON o.id = a.id
          WHERE o.owner = ? AND o.delete_after <= ? AND a.rowid < ? ORDER BY a.rowid DESC LIMIT ?
          """, arguments: [owner, Date().timeIntervalSince1970, page.before, page.limit + 1])
      return try rows.map { ($0["rowid"], try artifact(decode($0["id"]), in: database)) }
    }
  }

  package func link(_ historical: ArtifactID, to current: ArtifactID) async throws {
    try await queue.write { database in
      try requireAsset(current, in: database)
      try requireAsset(historical, in: database, active: false)
      let old = try snapshot(historical, in: database, history: false)
      let new = try usable(current, in: database)
      guard old.state == "deleted", !old.record.integrity.isInvalidated,
        let profile = old.record.fingerprint?.profile, profile == new.fingerprint?.profile
      else { throw APIError.conflict }
      try database.execute(
        sql: """
          INSERT OR IGNORE INTO asset_links(historical, replacement, kind)
          VALUES (?, ?, 'structural')
          """, arguments: [encode(historical), encode(current)])
    }
  }
}
