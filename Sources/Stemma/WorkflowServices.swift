import Foundation

/// The executor owns the output files until their upload grants have been fulfilled.
/// Run IDs isolate concurrent invocations of the same workflow.
protocol WorkflowStepExecutor: Sendable {
  /// Input URLs are private, checked copies valid only for the duration of this call.
  func execute(
    runID: UUID, step: String, microVM: WorkflowDefinition.MicroVM, inputs: [String: URL]
  ) async throws -> [String: ArtifactUpload]

  func transfer(
    _ grant: UploadGrant, runID: UUID, for output: WorkflowDefinition.Endpoint
  ) async throws
}

protocol WorkflowUploads: Sendable {
  func begin(_ upload: ArtifactUpload) async throws -> UploadGrant
  func complete(_ id: ArtifactID) async throws -> ArtifactID
}

extension ArtifactUploads: WorkflowUploads {}

protocol WorkflowArtifacts: Sendable {
  func inspect(_ id: ArtifactID) async throws -> ArtifactRecord
  /// Stage the pinned bytes, checking the digest and length before returning.
  func fetch(_ id: ArtifactID) async throws -> StagedArtifact
  /// Return only after the reference has been committed to the catalog.
  func generateReference(
    for id: ArtifactID, profile: FingerprintProfile
  ) async throws -> FingerprintReference
}

extension ArtifactCatalog: WorkflowArtifacts {
  func generateReference(
    for id: ArtifactID, profile: FingerprintProfile
  ) async throws -> FingerprintReference {
    let jobID = try await generateFingerprint(id, profile: profile)
    // Dispatch acknowledges submission. Only the durable verdict releases the output.
    while true {
      try Task.checkCancellation()
      let job = try await repository.job(jobID)
      switch job.status {
      case .generated(let reference): return reference
      case .queued, .running: try await Task.sleep(for: .milliseconds(100))
      default: throw WorkflowError.fingerprintFailed(jobID, job.status)
      }
    }
  }
}
