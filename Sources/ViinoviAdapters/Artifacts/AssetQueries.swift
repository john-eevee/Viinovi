import Foundation
import GRDB
import ViinoviCore

extension SQLiteArtifactRepository {
  package func ownedJob(_ id: FingerprintJobID) async throws -> FingerprintJob {
    let result = try await job(id)
    try await queue.read { try requireAsset(result.artifact.id, in: $0, active: false) }
    return result
  }

  package func fingerprintHistory(
    asset: ArtifactID?, status: String?, page: Page
  ) async throws -> [(Int64, FingerprintJob)] {
    try await queue.read { database in
      if let asset { try requireAsset(asset, in: database, active: false) }
      let rows = try Row.fetchCursor(
        database,
        sql: requestQuery + " " + """
          JOIN asset_owners o ON o.id = a.id
          WHERE o.owner = :owner AND r.sequence < :before AND (:asset IS NULL OR a.id = :asset)
          ORDER BY r.sequence DESC
          """, arguments: ["owner": owner, "before": page.before, "asset": try asset.map(encode)])
      var result: [(Int64, FingerprintJob)] = []
      while let row = try rows.next() {
        let job = try readRequest(row).job
        if let status, job.status.label != status { continue }
        result.append((row["sequence"], job))
        if result.count > page.limit { break }
      }
      return result
    }
  }
}

extension ArtifactCatalog {
  package func structuralRoot(_ reference: FingerprintReference) async throws -> Data {
    guard reference.blob.byteCount <= 4096 else { throw ArtifactCatalogError.invalidReference }
    let file = try await stage(reference.blob, storageChecksum: nil)
    defer { try? file.discard() }
    let fingerprint = try JSONDecoder().decode(
      StructuralFingerprintFile.self, from: Data(contentsOf: file.fileURL))
    try fingerprint.validate(reference)
    return fingerprint.rootDigest
  }
}
