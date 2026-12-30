import Foundation
import GRDB
import Logging
import ServiceLifecycle

/// The expected byte identity a client declares before an upload begins.
///
/// The caller supplies only the whole-file SHA-256, byte count and optional descriptive name;
/// the server chooses the storage key and records the reservation.
struct ArtifactUpload: Codable, Sendable {
  /// The raw 32-byte SHA-256 digest of the complete file.
  let sha256: Data
  /// The exact size of the complete file in bytes.
  let byteCount: UInt64
  /// An optional original filename kept as descriptive metadata only.
  let originalName: String?

  /// Whether the digest has exactly 32 bytes and fits the maximum supported object size.
  ///
  /// This validates only length bounds; the bytes actually stored are verified at completion.
  var isValid: Bool {
    sha256.count == 32 && byteCount <= MultipartPlan.maximumSize
  }

  /// The upload identity as a canonical `sha256` artifact digest.
  var digest: ArtifactDigest { ArtifactDigest(algorithm: "sha256", bytes: sha256) }
}

/// Durable reservation for an upload that has not yet been published.
///
/// SQLite stores this state so progress, resume and completion can continue after a restart.
struct PendingUpload: Codable, Sendable {
  /// The storage namespace identifier for the reservation, which resume must match.
  let storage: String
  /// The accepted upload identity and descriptive metadata.
  let request: ArtifactUpload
  /// Multipart session state when the upload uses multipart transfer, or `nil` for a single
  /// PUT upload.
  var multipart: MultipartSession?
}

/// A presigned single-PUT upload grant for a file within the single-PUT limit.
struct SignedUpload: Codable, Sendable {
  /// The reservation identifier the client uses to complete or inspect the upload.
  let uploadID: UUID
  /// The signed object URL to PUT the raw file bytes to.
  let url: URL
  /// The HTTP headers that must accompany the PUT request unchanged.
  let headers: [String: String]
  /// Lifetime of the signed URL in seconds.
  let expiresInSeconds: Int
}

/// Errors thrown by upload coordination, multipart planning and upload persistence.
enum UploadError: Error {
  /// The upload identity failed validation, or a requested part number is outside the plan.
  case invalidRequest
  /// No upload reservation exists for the identifier.
  case unknownUpload
  /// Assembly was attempted before every expected multipart part was uploaded.
  case incomplete
  /// The operation requires a pending multipart upload that has not yet been assembled or
  /// published.
  case invalidState
}

/// Only the server chooses the key and records the expected identity. Completion
/// accepts an ID alone, so a client cannot substitute a different object or digest.
///
/// Coordinates direct-to-storage uploads for one configured bucket: reuse of verified blobs,
/// reservation state, signed part URLs, completion verification and redundant version cleanup.
struct ArtifactUploads: Sendable {
  /// The S3 connector used for presigning, multipart operations, verification and cleanup.
  let storage: S3ArtifactStorage
  /// The repository holding upload reservations, verified-blob reuse state and cleanup work.
  let repository: SQLiteArtifactRepository

  /// Starts an upload request and returns the client's next action.
  ///
  /// Validates the expected identity. If a verified canonical blob with the same digest, byte
  /// count and storage namespace exists and still matches storage, registers a new artifact
  /// alias and returns `.reused` without a transfer. Otherwise reserves an upload: a presigned
  /// single PUT at or below `MultipartPlan.singlePutLimit`, or a newly started multipart
  /// session with its initial grant. If reserving a multipart upload fails, the provider
  /// upload is aborted on a best-effort basis before the error is rethrown.
  ///
  /// - Parameter upload: The client-supplied expected file identity and optional name.
  /// - Returns: A reused result, a signed single PUT, or a multipart progress grant.
  /// - Throws: `UploadError.invalidRequest`, storage or persistence errors.
  func begin(_ upload: ArtifactUpload) async throws -> UploadGrant {
    guard upload.isValid else { throw UploadError.invalidRequest }
    let id = ArtifactID()
    if let candidate = try await reusable(upload), try await repository.reuse(candidate, id: id) {
      return .reused(ReusedUpload(artifactID: id.rawValue, reused: true))
    }
    var pending = PendingUpload(storage: storage.bucket.absoluteString, request: upload)
    if upload.byteCount <= MultipartPlan.singlePutLimit {
      let signed = try storage.presign(upload, id: id)
      try await repository.reserve(pending, id: id)
      return .single(signed)
    }
    let session = try await storage.startMultipart(id)
    pending.multipart = session
    do {
      try await repository.reserve(pending, id: id)
    } catch {
      // A reservation that failed to commit must not leave a billable S3 upload.
      try? await storage.abort(id, session: session)
      throw error
    }
    return .multipart(grant(id, plan: MultipartPlan(byteCount: upload.byteCount)))
  }

  /// Loads a reservation and ensures it belongs to the configured storage namespace.
  ///
  /// - Parameter id: The reservation identifier.
  /// - Returns: The pending upload, or `nil` when the upload has already been published.
  /// - Throws: `UploadError.unknownUpload` when no reservation row exists, or
  ///   `S3Error.invalidLocation` when the reservation belongs to another storage namespace.
  private func pending(_ id: ArtifactID) async throws -> PendingUpload? {
    let pending = try await repository.pending(id)
    if let pending, pending.storage != storage.bucket.absoluteString {
      throw S3Error.invalidLocation
    }
    return pending
  }

  /// Builds a multipart progress grant for a reservation.
  ///
  /// - Parameters:
  ///   - id: The reservation identifier.
  ///   - plan: The stable part layout derived from the upload byte count.
  ///   - parts: Part numbers already uploaded with the expected size.
  ///   - assembled: Whether the multipart object has been assembled and pinned.
  /// - Returns: The client-facing multipart grant.
  private func grant(
    _ id: ArtifactID, plan: MultipartPlan, parts: [Int] = [], assembled: Bool = false
  ) -> MultipartGrant {
    MultipartGrant(
      uploadID: id.rawValue, partSize: plan.partSize, partCount: plan.partCount,
      uploadedParts: parts, assembled: assembled
    )
  }

  /// Reports multipart upload progress and recovers an already assembled upload.
  ///
  /// Returns `nil` once the upload has been published. A pending single-PUT upload has no
  /// multipart session and is rejected. Otherwise lists accepted parts from storage. When
  /// storage reports the part list is gone, treats it as assembly whose response was lost:
  /// recovers the pinned object version and stores it, or returns `nil` if publication
  /// completed concurrently.
  ///
  /// - Parameter id: The reservation identifier.
  /// - Returns: A multipart grant with accepted part numbers or the assembled flag, or `nil`
  ///   after publication.
  /// - Throws: `UploadError.unknownUpload`, `.invalidState`, `S3Error` or persistence errors.
  func progress(_ id: ArtifactID) async throws -> MultipartGrant? {
    guard let upload = try await pending(id) else { return nil }
    guard let session = upload.multipart else { throw UploadError.invalidState }
    let plan = MultipartPlan(byteCount: upload.request.byteCount)
    if session.location != nil { return grant(id, plan: plan, assembled: true) }
    do {
      let parts = try await storage.listParts(id, session: session, plan: plan)
      return grant(id, plan: plan, parts: parts.map(\.number))
    } catch S3Error.missingObject {
      // S3 removes the part list on assembly, even if the response was lost.
      let location = try await storage.recoverAssembly(id)
      guard try await repository.pin(location, id: id) != nil else { return nil }
      return grant(id, plan: plan, assembled: true)
    }
  }

  /// Issues a fresh signed URL for one missing multipart part.
  ///
  /// Requires a pending multipart upload whose object has not yet been assembled. The URL
  /// grants a PUT for the exact byte range of the requested part.
  ///
  /// - Parameters:
  ///   - id: The reservation identifier.
  ///   - number: The one-based part number to upload.
  /// - Returns: The signed part URL, byte offset, expected byte count and expiry.
  /// - Throws: `UploadError.unknownUpload`, `.invalidState`, `.invalidRequest` for an
  ///   out-of-range part number, `S3Error` or persistence errors.
  func signPart(_ id: ArtifactID, number: Int) async throws -> SignedPart {
    guard let upload = try await pending(id), let session = upload.multipart,
      session.location == nil
    else { throw UploadError.invalidState }
    let plan = MultipartPlan(byteCount: upload.request.byteCount)
    return try storage.signPart(id, session: session, plan: plan, number: number)
  }

  /// Verifies the uploaded object and publishes its artifact registration.
  ///
  /// If the upload was already published, returns the original artifact ID. For multipart
  /// uploads, reuses a pinned location or assembles the parts, pins the resulting version and
  /// streams that exact version to verify byte count and SHA-256. Single PUTs are confirmed
  /// with pinned metadata. Publication then repeats until it commits under the SQLite write
  /// lock: it binds the new registration to an existing canonical verified blob and queues a
  /// redundant version for cleanup, or records the new verified blob as canonical.
  ///
  /// - Parameter id: The reservation identifier.
  /// - Returns: The stable artifact ID for this upload, including on repeated completion.
  /// - Throws: `UploadError.unknownUpload`, `.incomplete` for missing multipart parts,
  ///   `S3Error` or persistence errors.
  func complete(_ id: ArtifactID) async throws -> ArtifactID {
    guard let upload = try await pending(id) else { return id }
    let registration: ArtifactRegistration
    if let session = upload.multipart {
      let location: ArtifactLocation
      if let pinned = session.location {
        location = pinned
      } else {
        let plan = MultipartPlan(byteCount: upload.request.byteCount)
        let assembled = try await storage.assemble(id, session: session, plan: plan)
        guard let pinned = try await repository.pin(assembled, id: id) else { return id }
        location = pinned
      }
      registration = try await storage.verifyMultipart(upload.request, location: location)
    } else {
      registration = try await storage.confirm(upload.request, id: id)
    }
    // A competing completion may have published a version during verification.
    // Check that version outside SQLite, then compare it again under the write lock.
    while true {
      let candidate = try await reusable(upload.request)
      if try await repository.publish(registration, id: id, candidate: candidate) { break }
    }
    return id
  }

  /// Finds and revalidates a canonical verified blob for reuse.
  ///
  /// A canonical blob that no longer matches storage is retired from the reuse index so the
  /// upload takes the normal transfer path.
  ///
  /// - Parameter upload: The request whose digest, byte count and storage namespace identify
  ///   the canonical blob.
  /// - Returns: A registration bound to the canonical blob, or `nil` when no canonical blob
  ///   exists or revalidation fails.
  /// - Throws: `S3Error.uploadMismatch` for a conflicting byte count, storage errors or
  ///   persistence errors.
  private func reusable(_ upload: ArtifactUpload) async throws -> ArtifactRegistration? {
    guard
      let candidate = try await repository.canonical(upload, storage: storage.bucket.absoluteString)
    else { return nil }
    if try await storage.matches(candidate.blob) { return candidate }
    try await repository.retire(candidate.blob.location)
    return nil
  }

  /// Aborts an unfinished multipart upload and removes its reservation.
  ///
  /// Requires a pending multipart upload whose object has not yet been assembled or published.
  /// The provider multipart upload is deleted before the reservation row is removed.
  ///
  /// - Parameter id: The reservation identifier.
  /// - Throws: `UploadError.unknownUpload`, `.invalidState`, `S3Error` or persistence errors.
  func abort(_ id: ArtifactID) async throws {
    guard let upload = try await pending(id), let session = upload.multipart,
      session.location == nil
    else { throw UploadError.invalidState }
    try await storage.abort(id, session: session)
    try await repository.removeAborted(id)
  }
}

extension ArtifactUploads: WorkflowFileTransfer {
  func upload(_ file: URL, size: UInt64, grant: UploadGrant) async throws {
    switch grant {
    case .reused: return
    case .single(let signed):
      try await storage.putFile(
        file, to: signed.url, headers: signed.headers, range: 0..<Int64(size))
    case .multipart(let multipart):
      let id = ArtifactID(multipart.uploadID)
      do {
        guard multipart.partCount > 0 else { throw UploadError.invalidState }
        for number in 1...multipart.partCount {
          try Task.checkCancellation()
          let part = try await signPart(id, number: number)
          let start = Int64(part.offset)
          try await storage.putFile(
            file, to: part.url, range: start..<(start + Int64(part.byteCount)))
        }
      } catch {
        try? await abort(id)
        throw error
      }
    }
  }
}

/// Service lifecycle hook that periodically retries redundant storage version cleanup.
extension ArtifactUploads: Service {
  /// Runs periodic redundant-version cleanup until graceful shutdown.
  ///
  /// Runs cleanup immediately, then sleeps for 60 seconds between passes. Graceful shutdown
  /// cancellation returns cleanly; other cleanup or persistence errors propagate.
  ///
  /// - Throws: Persistence or cleanup errors other than graceful cancellation.
  func run() async throws {
    do {
      try await cancelWhenGracefulShutdown {
        while !Task.isCancelled {
          try await cleanRedundantVersions()
          try await Task.sleep(for: .seconds(60))
        }
      }
    } catch is CancellationError {
      return
    }
  }

  /// Retry after restart and independently of upload responses. A failure on
  /// one version must not block the rest of the queue.
  ///
  /// Reads the cleanup queue for this storage namespace and deletes each queued version that
  /// is still referenced by no registration. Successful deletions remove the queue entry. A
  /// failed deletion is logged and skipped; a cancellation observed while handling a failure
  /// is rethrown.
  ///
  /// - Throws: Repository errors or `CancellationError` when cancellation is observed.
  func cleanRedundantVersions() async throws {
    let versions = try await repository.redundantVersions(storage: storage.bucket.absoluteString)
    for location in versions {
      try Task.checkCancellation()
      do {
        try await storage.deleteRedundant(location)
      } catch {
        try Task.checkCancellation()
        Logger(label: "viinovi.uploads").warning(
          "Could not delete redundant object \(location.key)")
        continue
      }
      try await repository.finishCleanup(location)
    }
  }
}

/// Upload reservation and cleanup persistence for the SQLite artifact repository.
extension SQLiteArtifactRepository {
  /// Inserts a pending upload reservation with a caller-chosen identifier.
  ///
  /// - Parameters:
  ///   - upload: The pending upload state to persist.
  ///   - id: The reservation and future artifact identifier.
  /// - Throws: Persistence errors, including a constraint failure for a duplicate identifier.
  func reserve(_ upload: PendingUpload, id: ArtifactID) async throws {
    try await queue.write { database in
      try database.execute(
        sql: "INSERT INTO artifact_uploads(id, request) VALUES (?, ?)",
        arguments: [encode(id), encode(upload)]
      )
    }
  }

  /// Reads a pending upload reservation asynchronously.
  ///
  /// - Parameter id: The reservation identifier.
  /// - Returns: The pending upload, or `nil` when the reservation has already been published.
  /// - Throws: `UploadError.unknownUpload` when no reservation row exists, or decoding errors.
  func pending(_ id: ArtifactID) async throws -> PendingUpload? {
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
  func pin(_ location: ArtifactLocation, id: ArtifactID) async throws -> ArtifactLocation? {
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
  func removeAborted(_ id: ArtifactID) async throws {
    try await queue.write { database in
      guard let pending = try pending(id, in: database), pending.multipart?.location == nil
      else { throw UploadError.invalidState }
      try database.execute(
        sql: "DELETE FROM artifact_uploads WHERE id = ?", arguments: [encode(id)])
    }
  }

}
