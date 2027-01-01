import Foundation

/// Storage operations for direct uploads within one namespace.
package protocol UploadStorage: Sendable {
  var namespace: String { get }
  /// A missing part list signals that assembly may already have succeeded.
  func uploadedParts(
    _ id: ArtifactID, session: MultipartSession, plan: MultipartPlan
  ) async throws -> [Int]?
  func presign(_ upload: ArtifactUpload, id: ArtifactID) throws -> SignedUpload
  func startMultipart(_ id: ArtifactID) async throws -> MultipartSession
  func signPart(
    _ id: ArtifactID, session: MultipartSession, plan: MultipartPlan, number: Int
  ) throws -> SignedPart
  func assemble(
    _ id: ArtifactID, session: MultipartSession, plan: MultipartPlan
  ) async throws -> ArtifactLocation
  func recoverAssembly(_ id: ArtifactID) async throws -> ArtifactLocation
  func abort(_ id: ArtifactID, session: MultipartSession) async throws
  func putFile(
    _ file: URL, to url: URL, headers: [String: String], range: Range<Int64>
  ) async throws
  func verifyMultipart(
    _ upload: ArtifactUpload, location: ArtifactLocation
  ) async throws -> ArtifactRegistration
  func confirm(_ upload: ArtifactUpload, id: ArtifactID) async throws -> ArtifactRegistration
  func matches(_ blob: ArtifactBlob) async throws -> Bool
  func deleteRedundant(_ location: ArtifactLocation) async throws
}

/// Durable reservations and verified blob reuse across retries and restarts.
package protocol UploadRepository: ArtifactRepository {
  func reserve(_ upload: PendingUpload, id: ArtifactID) async throws
  func pending(_ id: ArtifactID) async throws -> PendingUpload?
  func pin(_ location: ArtifactLocation, id: ArtifactID) async throws -> ArtifactLocation?
  func removeAborted(_ id: ArtifactID) async throws
  func canonical(_ upload: ArtifactUpload, storage: String) async throws -> ArtifactRegistration?
  func retire(_ location: ArtifactLocation) async throws
  func reuse(_ candidate: ArtifactRegistration, id: ArtifactID) async throws -> Bool
  func publish(
    _ verified: ArtifactRegistration, id: ArtifactID, candidate: ArtifactRegistration?
  ) async throws -> Bool
  func redundantVersions(storage: String) async throws -> [ArtifactLocation]
  func finishCleanup(_ location: ArtifactLocation) async throws
}
