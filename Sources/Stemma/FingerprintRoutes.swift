import Foundation
import Hummingbird

private struct GenerationRequest: Decodable {
  let format: String
  let mode: String?
}

private struct AcceptedJob: ResponseEncodable {
  let jobID: UUID
}

private struct JobReport: ResponseEncodable {
  let jobID: UUID
  let artifactID: UUID
  let operation: String
  let profile: FingerprintProfile
  let status: String
  let detail: String?
  let reference: FingerprintReference?

  init(_ job: FingerprintJob) {
    jobID = job.id.rawValue
    artifactID = job.artifact.id.rawValue
    switch job.operation {
    case .generate(let value):
      operation = "generate"
      profile = value
    case .verify(let expected):
      operation = "verify"
      profile = expected.profile
    }
    status = job.status.label
    switch job.status {
    case .generated(let value): reference = value
    default: reference = nil
    }
    switch job.status {
    case .mismatched(let message), .failed(let message), .inconclusive(let message):
      detail = message
    default: detail = nil
    }
  }
}

extension FingerprintJobStatus {
  fileprivate var label: String {
    switch self {
    case .queued: "queued"
    case .running: "running"
    case .generated: "generated"
    case .matched: "matched"
    case .mismatched: "mismatched"
    case .inconclusive: "inconclusive"
    case .failed: "failed"
    case .cancelled: "cancelled"
    case .superseded: "superseded"
    }
  }
}

extension ArtifactCatalog {
  func addFingerprintRoutes(to router: Router<BasicRequestContext>) {
    router.post("artifacts/:id/fingerprints") { request, context in
      let input = try await request.decode(as: GenerationRequest.self, context: context)
      let profile = FingerprintProfile(
        format: input.format, algorithm: input.mode ?? "structural", schemaVersion: 1
      )
      guard profile.specification != nil else {
        throw HTTPError(.badRequest, message: "Unsupported fingerprint format or mode")
      }
      let id = ArtifactID(try identifier(context))
      let job = try await generateFingerprint(id, profile: profile)
      return EditedResponse(status: .accepted, response: AcceptedJob(jobID: job.rawValue))
    }

    router.post("artifacts/:id/verify") { _, context in
      let job = try await verify(ArtifactID(try identifier(context)))
      return EditedResponse(status: .accepted, response: AcceptedJob(jobID: job.rawValue))
    }

    router.get("fingerprint-jobs/:id") { _, context in
      let id = FingerprintJobID(try identifier(context))
      return EditedResponse(
        headers: [.cacheControl: "no-store"], response: JobReport(try await repository.job(id))
      )
    }

    router.delete("fingerprint-jobs/:id") { _, context in
      try await cancelFingerprintJob(FingerprintJobID(try identifier(context)))
      return HTTPResponse.Status.noContent
    }
  }

  private func identifier(_ context: BasicRequestContext) throws -> UUID {
    guard let id = UUID(uuidString: try context.parameters.require("id")) else {
      throw HTTPError(.badRequest)
    }
    return id
  }
}

extension ArtifactCatalogError: HTTPResponseError {
  var status: HTTPResponse.Status {
    switch self {
    case .unknownArtifact, .unknownJob: .notFound
    case .invalidated, .checksumMismatch, .missingReference, .referenceAlreadyAttached,
      .generationInProgress, .jobAlreadyFinished:
      .conflict
    case .unsupportedProfile: .badRequest
    case .storageLocationMismatch, .invalidStorageChecksum: .badGateway
    default: .internalServerError
    }
  }

  func response(from request: Request, context: some RequestContext) throws -> Response {
    try HTTPError(status, message: String(describing: self)).response(
      from: request, context: context)
  }
}
