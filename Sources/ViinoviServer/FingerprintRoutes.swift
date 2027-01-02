import Foundation
import Hummingbird
import ViinoviCore

/// The JSON body accepted by a fingerprint generation request.
private struct GenerationRequest: Decodable {
  /// The artifact format name understood by the fingerprint engine, such as `fasta` or `json`.
  let format: String
  /// The optional comparison mode name, such as `structural` or `order-independent`.
  ///
  /// When omitted, the route uses `structural`. Unsupported format and mode combinations are
  /// rejected with `400 Bad Request`.
  let mode: String?
}

/// The JSON body returned when a fingerprint job is accepted for asynchronous execution.
private struct AcceptedJob: ResponseEncodable {
  /// The identifier of the committed fingerprint job, used to poll or cancel it.
  let jobID: UUID
}

/// The JSON projection of a fingerprint job returned by the job status route.
///
/// The report exposes the job's identifiers, operation, profile and current status, plus the
/// generated reference or terminal diagnostic detail when present.
private struct JobReport: ResponseEncodable {
  /// The job identifier used to poll or cancel the job.
  let jobID: UUID
  /// The logical identifier of the registration being fingerprinted.
  let artifactID: UUID
  /// The operation name, `generate` or `verify`.
  let operation: String
  /// The format, comparison mode and schema version used by the job.
  let profile: FingerprintProfile
  /// The current job status label, such as `queued`, `running`, `matched` or `failed`.
  let status: String
  /// The diagnostic message for a `mismatched`, `failed` or `inconclusive` outcome, or `nil`.
  let detail: String?
  /// The generated immutable reference for a `generated` outcome, or `nil` otherwise.
  let reference: FingerprintReference?

  /// Creates a report by flattening a stored fingerprint job and its status.
  ///
  /// Generation jobs expose the requested profile; verification jobs expose the profile of the
  /// saved reference. The reference is included only when the status is `.generated`, and
  /// `detail` carries the associated message only for mismatched, failed or inconclusive
  /// outcomes.
  ///
  /// - Parameter job: The stored fingerprint job to project into a response body.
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
  /// The stable lowercase JSON label for this job status.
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
  /// Registers the asynchronous fingerprint routes for artifacts and jobs.
  ///
  /// The routes are:
  /// - `POST /artifacts/{id}/fingerprints`: decodes a `GenerationRequest` body, validates the
  ///   requested format and mode against the engine, commits a generation job for the artifact
  ///   and returns `202 Accepted` with the job identifier. An unsupported profile produces
  ///   `400 Bad Request`.
  /// - `POST /artifacts/{id}/verify`: commits a verification job against the artifact's
  ///   attached reference and returns `202 Accepted` with the job identifier.
  /// - `GET /fingerprint-jobs/{id}`: returns the job as a `JobReport` with
  ///   `Cache-Control: no-store` because the status is mutable.
  /// - `DELETE /fingerprint-jobs/{id}`: cancels the job and returns `204 No Content`.
  ///
  /// A missing or malformed path identifier or JSON body produces a `400 Bad Request`
  /// response through `HTTPError`. Catalog and repository errors are mapped to HTTP responses
  /// by the `ArtifactCatalogError` conformance.
  ///
  /// - Parameter router: The router to which the fingerprint routes are added.
  func addFingerprintRoutes(to router: Router<BasicRequestContext>) {
    // Start a generation job for an artifact using the requested format and mode.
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

    // Start a verification job comparing the artifact against its attached reference.
    router.post("artifacts/:id/verify") { _, context in
      let job = try await verify(ArtifactID(try identifier(context)))
      return EditedResponse(status: .accepted, response: AcceptedJob(jobID: job.rawValue))
    }

    // Report the current status and outcome of a fingerprint job.
    router.get("fingerprint-jobs/:id") { _, context in
      let id = FingerprintJobID(try identifier(context))
      return EditedResponse(
        headers: [.cacheControl: "no-store"], response: JobReport(try await repository.job(id))
      )
    }

    // Cancel an unfinished fingerprint job and discard its pending execution.
    router.delete("fingerprint-jobs/:id") { _, context in
      try await cancelFingerprintJob(FingerprintJobID(try identifier(context)))
      return HTTPResponse.Status.noContent
    }
  }

  /// Parses the `id` path parameter as a UUID.
  ///
  /// Both artifact and fingerprint job routes use the `id` parameter name.
  ///
  /// - Parameter context: The request context carrying the path parameters.
  /// - Returns: The parsed identifier value.
  /// - Throws: `HTTPError(.badRequest)` when `id` is missing or is not a valid UUID string.
  private func identifier(_ context: BasicRequestContext) throws -> UUID {
    guard let id = UUID(uuidString: try context.parameters.require("id")) else {
      throw HTTPError(.badRequest)
    }
    return id
  }
}

/// Maps artifact catalog and fingerprint job failures to HTTP statuses and error responses.
extension ArtifactCatalogError: HTTPResponseError {
  /// The HTTP status corresponding to each catalog error.
  ///
  /// Unknown artifacts and jobs return `404 Not Found`. State conflicts — quarantined
  /// artifacts, checksum mismatches, missing or duplicate references, active generation jobs
  /// and finished jobs — return `409 Conflict`. Unsupported fingerprint profiles return
  /// `400 Bad Request`. Storage location and checksum inconsistencies return
  /// `502 Bad Gateway`. Every other error, including invalid registrations, invalid references
  /// and internal catalog state errors, returns `500 Internal Server Error`.
  package var status: HTTPResponse.Status {
    switch self {
    case .unknownArtifact, .unknownJob: .notFound
    case .unavailable, .invalidated, .checksumMismatch, .missingReference,
      .referenceAlreadyAttached,
      .generationInProgress, .jobAlreadyFinished:
      .conflict
    case .unsupportedProfile: .badRequest
    case .storageLocationMismatch, .invalidStorageChecksum: .badGateway
    default: .internalServerError
    }
  }

  /// Builds the HTTP error response for a catalog failure.
  ///
  /// The response is produced by `HTTPError` with the mapped status and the error's string
  /// description as its message.
  ///
  /// - Parameters:
  ///   - request: The request whose handling failed.
  ///   - context: The request context supplying the response encoder.
  /// - Returns: A response with the mapped status and error message.
  /// - Throws: An error if the error response cannot be encoded.
  package func response(
    from request: Request, context: some RequestContext
  ) throws -> Response {
    try HTTPError(status, message: String(describing: self)).response(
      from: request, context: context)
  }
}
