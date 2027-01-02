import Foundation
import GRDB
import ViinoviCore

extension Database {
  /// Serialize version checks with migration so concurrent openers see a complete schema.
  ///
  /// Reads `PRAGMA user_version` and applies each pending migration in fallthrough order. A
  /// fresh database creates the baseline schema and then applies every later migration, ending
  /// at version 6. Callers run the migration inside a single write transaction so concurrent
  /// openers cannot observe a partially migrated schema.
  ///
  /// Migration steps triggered by the stored version:
  /// - 0: creates the initial artifact, reference, observation and verification tables.
  /// - 1: adds `artifact_uploads` for pending upload requests and completed artifact links.
  /// - 2: rebuilds `verification_requests` to support both generation and verification jobs.
  /// - 3: adds blob locations, the verified-blob reuse index and the redundant-version cleanup
  ///   queue, backfills existing locations from each stored registration, and sets
  ///   `PRAGMA user_version` to 4 without assuming old bytes were verified.
  /// - 4: adds ownership, deletion and workflow execution history.
  /// - 5: adds the run status event log and its triggers.
  /// - 6: does nothing.
  ///
  /// - Throws: `ArtifactCatalogError.unsupportedCatalogVersion(_:)` when the stored version is
  ///   unsupported, plus SQL and decoding errors.
  func migrate(legacyOwner: String) throws {
    let version = try Int.fetchOne(self, sql: "PRAGMA user_version")
    switch version {
    case 0:
      try execute(sql: Self.initialSchema)
      fallthrough
    case 1:
      try execute(
        sql: """
          CREATE TABLE artifact_uploads (
            id BLOB PRIMARY KEY NOT NULL,
            request BLOB,
            artifact_id BLOB UNIQUE REFERENCES artifacts(id),
            CHECK ((request IS NULL) != (artifact_id IS NULL)),
            CHECK (artifact_id IS NULL OR artifact_id = id)
          )
          """)
      fallthrough
    case 2:
      try execute(sql: Self.fingerprintMigration)
      fallthrough
    case 3:
      try execute(sql: Self.blobMigration)
      // Index old locations for safety, without assuming their bytes were verified.
      let decoder = JSONDecoder()
      for row in try Row.fetchAll(self, sql: "SELECT id, registration FROM artifacts") {
        let registration = try decoder.decode(ArtifactRegistration.self, from: row["registration"])
        try execute(
          sql: "UPDATE artifacts SET location = ? WHERE id = ?",
          arguments: [registration.blob.location.indexKey(), row["id"] as Data]
        )
      }
      fallthrough
    case 4:
      try execute(sql: Self.executionSchema)
      try execute(
        sql: """
          INSERT OR IGNORE INTO asset_owners(id, owner)
          SELECT id, ? FROM artifacts UNION SELECT id, ? FROM artifact_uploads
          """, arguments: [legacyOwner, legacyOwner])
      fallthrough
    case 5:
      try execute(sql: Self.runEventSchema)
      try execute(sql: "PRAGMA user_version = 6")
    case 6:
      break
    default:
      throw ArtifactCatalogError.unsupportedCatalogVersion(version ?? -1)
    }
  }

  /// SQL for the version 3 migration to version 4.
  ///
  /// Adds the indexed `artifacts.location` column, the `verified_blobs` reuse index keyed by
  /// storage namespace, digest algorithm and raw digest, and the `redundant_versions` cleanup
  /// queue. The caller backfills existing locations before committing the new user version.
  private static let blobMigration = """
    ALTER TABLE artifacts ADD COLUMN location BLOB;
    CREATE INDEX artifacts_location ON artifacts(location);
    CREATE TABLE verified_blobs (
      storage TEXT NOT NULL,
      algorithm TEXT NOT NULL,
      digest BLOB NOT NULL,
      byte_count INTEGER NOT NULL CHECK(byte_count >= 0),
      location BLOB NOT NULL UNIQUE,
      has_checksum INTEGER NOT NULL,
      PRIMARY KEY(storage, algorithm, digest)
    );
    CREATE TABLE redundant_versions (
      location BLOB PRIMARY KEY NOT NULL,
      storage TEXT NOT NULL
    );
    CREATE INDEX redundant_storage ON redundant_versions(storage);
    """

  /// SQL for the baseline catalog schema created for a fresh database.
  ///
  /// Creates `artifacts` with a digest index, `fingerprint_references` with a trigger that
  /// rejects updates, `observations` with an ordered lookup index, and `verification_requests`
  /// with constraints that prevent contradictory outcome and claim states plus partial indexes
  /// for the single active request per artifact and the queued-request order.
  private static let initialSchema = """
    CREATE TABLE artifacts (
      id BLOB PRIMARY KEY NOT NULL,
      algorithm BLOB NOT NULL CHECK(length(algorithm) > 0),
      digest BLOB NOT NULL CHECK(length(digest) > 0),
      registration BLOB NOT NULL,
      registered_at BLOB NOT NULL,
      integrity BLOB NOT NULL
    );
    CREATE INDEX artifacts_digest ON artifacts(algorithm, digest);
    CREATE TABLE fingerprint_references (
      artifact_id BLOB PRIMARY KEY NOT NULL REFERENCES artifacts(id),
      reference BLOB NOT NULL
    );
    CREATE TRIGGER immutable_reference BEFORE UPDATE ON fingerprint_references
    BEGIN
      SELECT RAISE(ABORT, 'Fingerprint references are immutable');
    END;
    CREATE TABLE observations (
      sequence INTEGER PRIMARY KEY,
      artifact_id BLOB NOT NULL REFERENCES artifacts(id),
      evidence BLOB NOT NULL
    );
    CREATE INDEX observations_artifact ON observations(artifact_id, sequence);
    CREATE TABLE verification_requests (
      sequence INTEGER PRIMARY KEY,
      id BLOB NOT NULL UNIQUE,
      artifact_id BLOB NOT NULL REFERENCES fingerprint_references(artifact_id),
      created_at BLOB NOT NULL,
      claim BLOB,
      outcome BLOB,
      finished_at BLOB,
      CHECK ((outcome IS NULL) = (finished_at IS NULL)),
      CHECK (finished_at IS NULL OR claim IS NULL)
    );
    CREATE INDEX requests_artifact ON verification_requests(artifact_id, sequence);
    CREATE UNIQUE INDEX one_active_request ON verification_requests(artifact_id)
      WHERE finished_at IS NULL;
    CREATE INDEX queued_requests ON verification_requests(sequence)
      WHERE finished_at IS NULL AND claim IS NULL;
    """

  // Existing verification rows already point to a reference. Generation needs
  // an artifact before its reference exists, so the two operations use distinct FKs.
  /// SQL for the version 2 migration to version 3.
  ///
  /// Rebuilds `verification_requests` so generation requests reference the artifact through
  /// `artifact_id` and carry `generation_profile`, while verification requests reference their
  /// immutable reference through `reference_id`. Existing rows are copied as verification
  /// requests targeting their existing reference, and the request indexes are recreated.
  private static let fingerprintMigration = """
    ALTER TABLE verification_requests RENAME TO previous_requests;
    CREATE TABLE verification_requests (
      sequence INTEGER PRIMARY KEY,
      id BLOB NOT NULL UNIQUE,
      artifact_id BLOB NOT NULL REFERENCES artifacts(id),
      reference_id BLOB REFERENCES fingerprint_references(artifact_id),
      generation_profile BLOB,
      created_at BLOB NOT NULL,
      claim BLOB,
      outcome BLOB,
      finished_at BLOB,
      CHECK ((reference_id IS NULL) != (generation_profile IS NULL)),
      CHECK (reference_id IS NULL OR reference_id = artifact_id),
      CHECK ((outcome IS NULL) = (finished_at IS NULL)),
      CHECK (finished_at IS NULL OR claim IS NULL)
    );
    INSERT INTO verification_requests(
      sequence, id, artifact_id, reference_id, created_at, claim, outcome, finished_at
    )
    SELECT sequence, id, artifact_id, artifact_id, created_at, claim, outcome, finished_at
    FROM previous_requests;
    DROP TABLE previous_requests;
    CREATE INDEX requests_artifact ON verification_requests(artifact_id, sequence);
    CREATE UNIQUE INDEX one_active_request ON verification_requests(artifact_id)
      WHERE finished_at IS NULL;
    CREATE INDEX queued_requests ON verification_requests(sequence)
      WHERE finished_at IS NULL AND claim IS NULL;
    """
}
