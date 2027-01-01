import Foundation

/// The expected byte identity a client declares before an upload begins.
///
/// The caller supplies only the whole-file SHA-256, byte count and optional descriptive name;
/// the server chooses the storage key and records the reservation.
package struct ArtifactUpload: Codable, Sendable {
  /// The raw 32-byte SHA-256 digest of the complete file.
  package let sha256: Data
  /// The exact size of the complete file in bytes.
  package let byteCount: UInt64
  /// An optional original filename kept as descriptive metadata only.
  package let originalName: String?

  /// Whether the digest has exactly 32 bytes and fits the maximum supported object size.
  ///
  /// This validates only length bounds; the bytes actually stored are verified at completion.
  package var isValid: Bool {
    sha256.count == 32 && byteCount <= MultipartPlan.maximumSize
  }

  /// The upload identity as a canonical `sha256` artifact digest.
  package var digest: ArtifactDigest { ArtifactDigest(algorithm: "sha256", bytes: sha256) }

  package init(sha256: Data, byteCount: UInt64, originalName: String?) {
    self.sha256 = sha256
    self.byteCount = byteCount
    self.originalName = originalName
  }
}

/// Durable reservation for an upload that has not yet been published.
///
/// SQLite stores this state so progress, resume and completion can continue after a restart.
package struct PendingUpload: Codable, Sendable {
  /// The storage namespace identifier for the reservation, which resume must match.
  package let storage: String
  /// The accepted upload identity and descriptive metadata.
  package let request: ArtifactUpload
  /// Multipart session state when the upload uses multipart transfer, or `nil` for a single
  /// PUT upload.
  package var multipart: MultipartSession?
}

/// A presigned single-PUT upload grant for a file within the single-PUT limit.
package struct SignedUpload: Codable, Sendable {
  /// The reservation identifier the client uses to complete or inspect the upload.
  let uploadID: UUID
  /// The signed object URL to PUT the raw file bytes to.
  let url: URL
  /// The HTTP headers that must accompany the PUT request unchanged.
  let headers: [String: String]
  /// Lifetime of the signed URL in seconds.
  let expiresInSeconds: Int

  package init(uploadID: UUID, url: URL, headers: [String: String], expiresInSeconds: Int) {
    self.uploadID = uploadID
    self.url = url
    self.headers = headers
    self.expiresInSeconds = expiresInSeconds
  }
}

/// Errors thrown by upload coordination, multipart planning and upload persistence.
package enum UploadError: Error {
  /// The upload identity failed validation, or a requested part number is outside the plan.
  case invalidRequest
  /// No upload reservation exists for the identifier.
  case unknownUpload
  /// Assembly was attempted before every expected multipart part was uploaded.
  case incomplete
  /// The operation requires a pending multipart upload that has not yet been assembled or
  /// published.
  case invalidState
  /// The reservation belongs to a different storage namespace.
  case invalidLocation
}

/// Only the server chooses the key and records the expected identity. Completion
/// accepts an ID alone, so a client cannot substitute a different object or digest.
///
/// Coordinates direct-to-storage uploads for one configured bucket: reuse of verified blobs,
/// reservation state, signed part URLs, completion verification and redundant version cleanup.
package struct ArtifactUploads: Sendable {
  /// The storage connector used for presigning, multipart operations, verification and cleanup.
  package let storage: any UploadStorage
  /// The repository holding upload reservations, verified-blob reuse state and cleanup work.
  package let repository: any UploadRepository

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
  package func begin(_ upload: ArtifactUpload) async throws -> UploadGrant {
    guard upload.isValid else { throw UploadError.invalidRequest }
    let id = ArtifactID()
    if let candidate = try await reusable(upload), try await repository.reuse(candidate, id: id) {
      return .reused(ReusedUpload(artifactID: id.rawValue, reused: true))
    }
    var pending = PendingUpload(storage: storage.namespace, request: upload)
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
      // A reservation that failed to commit must not leave a billable multipart upload.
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
  ///   `UploadError.invalidLocation` when the reservation belongs to another storage namespace.
  private func pending(_ id: ArtifactID) async throws -> PendingUpload? {
    let pending = try await repository.pending(id)
    if let pending, pending.storage != storage.namespace {
      throw UploadError.invalidLocation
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
  /// - Throws: `UploadError.unknownUpload`, `.invalidState`, storage errors or persistence errors.
  package func progress(_ id: ArtifactID) async throws -> MultipartGrant? {
    guard let upload = try await pending(id) else { return nil }
    guard let session = upload.multipart else { throw UploadError.invalidState }
    let plan = MultipartPlan(byteCount: upload.request.byteCount)
    if session.location != nil { return grant(id, plan: plan, assembled: true) }
    if let parts = try await storage.uploadedParts(id, session: session, plan: plan) {
      return grant(id, plan: plan, parts: parts)
    }
    // The provider may have assembled the object before the response was lost.
    let location = try await storage.recoverAssembly(id)
    guard try await repository.pin(location, id: id) != nil else { return nil }
    return grant(id, plan: plan, assembled: true)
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
  ///   out-of-range part number, storage errors or persistence errors.
  package func signPart(_ id: ArtifactID, number: Int) async throws -> SignedPart {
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
  ///   storage errors or persistence errors.
  package func complete(_ id: ArtifactID) async throws -> ArtifactID {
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
  /// - Throws: Storage errors, including a conflicting byte count, or persistence errors.
  private func reusable(_ upload: ArtifactUpload) async throws -> ArtifactRegistration? {
    guard
      let candidate = try await repository.canonical(upload, storage: storage.namespace)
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
  /// - Throws: `UploadError.unknownUpload`, `.invalidState`, storage errors or persistence errors.
  package func abort(_ id: ArtifactID) async throws {
    guard let upload = try await pending(id), let session = upload.multipart,
      session.location == nil
    else { throw UploadError.invalidState }
    try await storage.abort(id, session: session)
    try await repository.removeAborted(id)
  }

  package init(storage: any UploadStorage, repository: any UploadRepository) {
    self.storage = storage
    self.repository = repository
  }
}

extension ArtifactUploads: WorkflowFileTransfer {
  package func upload(_ file: URL, size: UInt64, grant: UploadGrant) async throws {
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
            file, to: part.url, headers: [:], range: start..<(start + Int64(part.byteCount)))
        }
      } catch {
        try? await abort(id)
        throw error
      }
    }
  }
}
