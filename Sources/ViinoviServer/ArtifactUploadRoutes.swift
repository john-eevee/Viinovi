import Foundation
import Hummingbird
import ViinoviAdapters
import ViinoviCore

/// Encodes an upload-start grant through the request's configured response encoder.
///
/// `UploadGrant` cases flatten to one JSON object, so the route returns the reused,
/// single-PUT or multipart response shape without a discriminator field.
extension UploadGrant: ResponseEncodable {}

/// Encodes multipart progress as the JSON response to a progress query.
extension MultipartGrant: ResponseEncodable {}

/// Encodes a signed part URL as the JSON response to a part-signing request.
extension SignedPart: ResponseEncodable {}

/// The JSON body returned once an upload has been published as an artifact.
///
/// Progress queries return this body instead of a grant after completion, and the complete
/// route returns it after verification succeeds. Repeating completion returns the same
/// identifier.
private struct CompletedUpload: ResponseEncodable {
  /// The artifact registration identifier, equal to the upload reservation identifier.
  let artifactID: UUID
}

/// HTTP routes that expose upload coordination for direct-to-storage uploads.
extension API {
  /// Registers the direct-to-storage upload routes under `artifacts/uploads`.
  ///
  /// The routes are:
  /// - `POST /artifacts/uploads`: decodes an `ArtifactUpload` and returns the `UploadGrant`
  ///   from `begin(_:)` with status `201 Created`.
  /// - `GET /artifacts/uploads/{id}`: returns the active multipart `MultipartGrant`, or a
  ///   `CompletedUpload` once the upload has been published.
  /// - `POST /artifacts/uploads/{id}/parts/{number}`: returns a fresh `SignedPart` for the
  ///   one-based multipart part number.
  /// - `POST /artifacts/uploads/{id}/complete`: verifies the uploaded bytes and publishes the
  ///   artifact, returning a `CompletedUpload`.
  /// - `DELETE /artifacts/uploads/{id}`: aborts an unfinished multipart upload and returns
  ///   `204 No Content`.
  ///
  /// Start, progress and part-signing responses set `Cache-Control: no-store` because they
  /// carry signed URLs or mutable upload state. A missing or malformed path identifier, part
  /// number or JSON body produces a `400 Bad Request` response through `HTTPError`.
  ///
  /// - Parameter router: The router to which the upload routes are added.
  func addUploadRoutes(to router: Router<APIContext>) {
    let routes = router.group("artifacts/uploads")
    // Start an upload: reuse a verified blob, sign a single PUT or start multipart parts.
    routes.post { request, context in
      let upload = try await request.decode(as: ArtifactUpload.self, context: context)
      let grant = try await uploads(context).begin(upload)
      return EditedResponse(
        status: .created, headers: [.cacheControl: "no-store"], response: grant)
    }

    // Report multipart progress, or confirm publication with the artifact identifier.
    routes.get(":id") { request, context -> Response in
      let id = try await uploadID(context)
      if let grant = try await uploads(context).progress(id) {
        return try context.responseEncoder.encode(grant, from: request, context: context)
      }
      return try context.responseEncoder.encode(
        CompletedUpload(artifactID: id.rawValue), from: request, context: context)
    }

    // Issue a presigned PUT URL for one multipart part.
    routes.post(":id/parts/:number") { _, context in
      let id = try await uploadID(context)
      let number = try context.parameters.require("number", as: Int.self)
      let part = try await uploads(context).signPart(id, number: number)
      return EditedResponse(headers: [.cacheControl: "no-store"], response: part)
    }

    // Verify the uploaded object and publish its artifact registration.
    routes.post(":id/complete") { _, context in
      let artifact = try await uploads(context).complete(uploadID(context))
      return CompletedUpload(artifactID: artifact.rawValue)
    }

    // Abort an unfinished multipart upload and discard its reservation.
    routes.delete(":id") { _, context in
      try await uploads(context).abort(uploadID(context))
      return HTTPResponse.Status.noContent
    }
  }

  /// Extracts and validates the upload identifier from the request path parameters.
  ///
  /// - Parameter context: The request context carrying the `id` path parameter.
  /// - Returns: The parsed upload reservation identifier.
  /// - Throws: `HTTPError(.badRequest)` when `id` is missing or is not a valid UUID string.
  private func uploadID(_ context: APIContext) async throws -> ArtifactID {
    let id = try context.assetID()
    try await repository.scoped(to: context.owner).requireAsset(id)
    return id
  }
}

/// Maps upload coordination failures to HTTP statuses and client-facing JSON error messages.
///
/// Route handlers throw `UploadError` values directly; Hummingbird uses this conformance to
/// turn them into responses.
extension UploadError: HTTPResponseError {
  /// The HTTP status corresponding to each upload error.
  ///
  /// Invalid request identities or part numbers return `400 Bad Request`, unknown
  /// reservations return `404 Not Found`, and incomplete or state-incompatible operations
  /// return `409 Conflict`.
  package var status: HTTPResponse.Status {
    switch self {
    case .invalidLocation: .badGateway
    case .invalidRequest: .badRequest
    case .unknownUpload: .notFound
    case .incomplete, .invalidState: .conflict
    }
  }

  /// Builds the client-facing JSON error response for an upload error.
  ///
  /// Each case maps to a fixed message describing the rejected request without exposing
  /// internal storage details.
  ///
  /// - Parameters:
  ///   - request: The request whose handling failed.
  ///   - context: The request context supplying the response encoder.
  /// - Returns: A response with the case's mapped status and error message.
  /// - Throws: An error if the error body cannot be encoded.
  package func response(
    from request: Request, context: some RequestContext
  ) throws -> Response {
    let message: String
    switch self {
    case .invalidLocation: message = "Storage request failed"
    case .invalidRequest: message = "Invalid SHA-256, upload size or part number"
    case .unknownUpload: message = "Unknown upload"
    case .incomplete: message = "Upload is missing one or more parts"
    case .invalidState: message = "This operation requires an active multipart upload"
    }
    return try HTTPError(status, message: message).response(from: request, context: context)
  }
}

/// Maps storage failures exposed by the upload routes to HTTP statuses and client messages.
///
/// Missing objects and state mismatches are reported as conflicts; all other storage or
/// configuration failures become bad-gateway responses.
extension S3Error: HTTPResponseError {
  /// The HTTP status corresponding to each storage error.
  ///
  /// `missingObject` and `uploadMismatch` return `409 Conflict`. Every other case returns
  /// `502 Bad Gateway`.
  package var status: HTTPResponse.Status {
    switch self {
    case .missingObject, .uploadMismatch: .conflict
    default: .badGateway
    }
  }

  /// Builds the client-facing JSON error response for a storage failure.
  ///
  /// - Parameters:
  ///   - request: The request whose handling failed.
  ///   - context: The request context supplying the response encoder.
  /// - Returns: A response with the mapped status and a message.
  /// - Throws: An error if the error body cannot be encoded.
  package func response(
    from request: Request, context: some RequestContext
  ) throws -> Response {
    let message: String
    switch self {
    case .missingObject: message = "Upload is not available"
    case .uploadMismatch: message = "Upload checksum, size or object state does not match"
    default: message = "Storage request failed"
    }
    return try HTTPError(status, message: message).response(from: request, context: context)
  }
}
