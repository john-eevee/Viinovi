import Foundation
import GRDB

struct ArtifactUpload: Codable, Sendable {
  let sha256: Data
  let byteCount: UInt64
  let originalName: String?

  var isValid: Bool {
    sha256.count == 32 && byteCount <= MultipartPlan.maximumSize
  }
}

struct PendingUpload: Codable, Sendable {
  let storage: String
  let request: ArtifactUpload
  var multipart: MultipartSession?
}

struct SignedUpload: Codable, Sendable {
  let uploadID: UUID
  let url: URL
  let headers: [String: String]
  let expiresInSeconds: Int
}

enum UploadError: Error {
  case invalidRequest
  case unknownUpload
  case incomplete
  case invalidState
}

/// Only the server chooses the key and records the expected identity. Completion
/// accepts an ID alone, so a client cannot substitute a different object or digest.
struct ArtifactUploads: Sendable {
  let storage: S3ArtifactStorage
  let repository: SQLiteArtifactRepository

  func begin(_ upload: ArtifactUpload) async throws -> UploadGrant {
    guard upload.isValid else { throw UploadError.invalidRequest }
    let id = ArtifactID()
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

  private func pending(_ id: ArtifactID) async throws -> PendingUpload? {
    let pending = try await repository.pending(id)
    if let pending, pending.storage != storage.bucket.absoluteString {
      throw S3Error.invalidLocation
    }
    return pending
  }

  private func grant(
    _ id: ArtifactID, plan: MultipartPlan, parts: [Int] = [], assembled: Bool = false
  ) -> MultipartGrant {
    MultipartGrant(
      uploadID: id.rawValue, partSize: plan.partSize, partCount: plan.partCount,
      uploadedParts: parts, assembled: assembled
    )
  }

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

  func signPart(_ id: ArtifactID, number: Int) async throws -> SignedPart {
    guard let upload = try await pending(id), let session = upload.multipart,
      session.location == nil
    else { throw UploadError.invalidState }
    let plan = MultipartPlan(byteCount: upload.request.byteCount)
    return try storage.signPart(id, session: session, plan: plan, number: number)
  }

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
    try await repository.publish(registration, id: id)
    return id
  }

  func abort(_ id: ArtifactID) async throws {
    guard let upload = try await pending(id), let session = upload.multipart,
      session.location == nil
    else { throw UploadError.invalidState }
    try await storage.abort(id, session: session)
    try await repository.removeAborted(id)
  }
}

extension SQLiteArtifactRepository {
  func reserve(_ upload: PendingUpload, id: ArtifactID) async throws {
    try await queue.write { database in
      try database.execute(
        sql: "INSERT INTO artifact_uploads(id, request) VALUES (?, ?)",
        arguments: [encode(id), encode(upload)]
      )
    }
  }

  func pending(_ id: ArtifactID) async throws -> PendingUpload? {
    try await queue.read { try pending(id, in: $0) }
  }

  private func pending(_ id: ArtifactID, in database: Database) throws -> PendingUpload? {
    guard
      let row = try Row.fetchOne(
        database, sql: "SELECT request FROM artifact_uploads WHERE id = ?", arguments: [encode(id)]
      )
    else { throw UploadError.unknownUpload }
    // A retry after publication returns the original ID, including after restart.
    return try (row["request"] as Data?).map { try decode($0) }
  }

  /// Keep the first assembled revision across restarts and concurrent completions.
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

  func removeAborted(_ id: ArtifactID) async throws {
    try await queue.write { database in
      guard let pending = try pending(id, in: database), pending.multipart?.location == nil
      else { throw UploadError.invalidState }
      try database.execute(
        sql: "DELETE FROM artifact_uploads WHERE id = ?", arguments: [encode(id)])
    }
  }

  func publish(_ registration: ArtifactRegistration, id: ArtifactID) async throws {
    try await queue.write { database in
      guard try pending(id, in: database) != nil else { return }
      try insert(registration, id: id, in: database)
      try database.execute(
        sql: "UPDATE artifact_uploads SET artifact_id = id, request = NULL WHERE id = ?",
        arguments: [encode(id)]
      )
    }
  }
}
