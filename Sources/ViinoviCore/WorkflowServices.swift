import Foundation

/// Each port owns a nonempty set of files keyed by their basename.
package typealias PortFiles<Value> = [String: [String: Value]]

package struct WorkflowInput: Sendable {
  package let url: URL
  package let handle: ArtifactHandle
  package let relativePath: String
}

package struct StepInvocation: Sendable {
  package let runID: UUID
  package let step: String
  package let microVM: WorkflowDefinition.MicroVM
  package let program: GuestProgram
}

/// The executor owns the output files until their upload grants have been fulfilled.
/// Run IDs isolate concurrent invocations of the same workflow.
package protocol WorkflowStepExecutor: Sendable {
  /// Input URLs are private, checked copies valid only for the duration of this call.
  func execute(
    _ invocation: StepInvocation, inputs: PortFiles<WorkflowInput>,
    outputs: [String: OutputSelector]
  ) async throws -> PortFiles<ArtifactUpload>

  func transfer(
    _ grant: UploadGrant, runID: UUID, for output: WorkflowDefinition.Endpoint, filename: String
  ) async throws

  /// Release the step's files after publication, including reuse and unsuccessful uploads.
  func release(runID: UUID, step: String) async throws
}

package protocol WorkflowFileTransfer: Sendable {
  func upload(_ file: URL, size: UInt64, grant: UploadGrant) async throws
}

package protocol WorkflowUploads: Sendable {
  func begin(_ upload: ArtifactUpload) async throws -> UploadGrant
  func complete(_ id: ArtifactID) async throws -> ArtifactID
}

extension ArtifactUploads: WorkflowUploads {}

package protocol WorkflowArtifacts: Sendable {
  func inspect(_ id: ArtifactID) async throws -> ArtifactRecord
  /// Stage the pinned bytes, checking the digest and length before returning.
  func fetch(_ id: ArtifactID) async throws -> StagedArtifact
  /// Return only after the reference has been committed to the catalog.
  func generateReference(
    for id: ArtifactID, profile: FingerprintProfile
  ) async throws -> FingerprintReference
}

extension ArtifactCatalog: WorkflowArtifacts {
  package func generateReference(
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
