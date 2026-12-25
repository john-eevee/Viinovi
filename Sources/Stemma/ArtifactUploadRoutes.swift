import Foundation
import Hummingbird

extension UploadGrant: ResponseEncodable {}
extension MultipartGrant: ResponseEncodable {}
extension SignedPart: ResponseEncodable {}

private struct CompletedUpload: ResponseEncodable {
  let artifactID: UUID
}

extension ArtifactUploads {
  func addRoutes(to router: Router<BasicRequestContext>) {
    let routes = router.group("artifacts/uploads")
    routes.post { request, context in
      let upload = try await request.decode(as: ArtifactUpload.self, context: context)
      let grant = try await begin(upload)
      return EditedResponse(
        status: .created, headers: [.cacheControl: "no-store"], response: grant)
    }

    routes.get(":id") { request, context -> Response in
      let id = try uploadID(context)
      if let grant = try await progress(id) {
        return try context.responseEncoder.encode(grant, from: request, context: context)
      }
      return try context.responseEncoder.encode(
        CompletedUpload(artifactID: id.rawValue), from: request, context: context)
    }

    routes.post(":id/parts/:number") { _, context in
      let id = try uploadID(context)
      let number = try context.parameters.require("number", as: Int.self)
      let part = try await signPart(id, number: number)
      return EditedResponse(headers: [.cacheControl: "no-store"], response: part)
    }

    routes.post(":id/complete") { _, context in
      let artifact = try await complete(uploadID(context))
      return CompletedUpload(artifactID: artifact.rawValue)
    }

    routes.delete(":id") { _, context in
      try await abort(uploadID(context))
      return HTTPResponse.Status.noContent
    }
  }

  private func uploadID(_ context: BasicRequestContext) throws -> ArtifactID {
    guard let id = UUID(uuidString: try context.parameters.require("id")) else {
      throw HTTPError(.badRequest)
    }
    return ArtifactID(id)
  }
}

extension UploadError: HTTPResponseError {
  var status: HTTPResponse.Status {
    switch self {
    case .invalidRequest: .badRequest
    case .unknownUpload: .notFound
    case .incomplete, .invalidState: .conflict
    }
  }

  func response(from request: Request, context: some RequestContext) throws -> Response {
    let message: String
    switch self {
    case .invalidRequest: message = "Invalid SHA-256, upload size or part number"
    case .unknownUpload: message = "Unknown upload"
    case .incomplete: message = "Upload is missing one or more parts"
    case .invalidState: message = "This operation requires an active multipart upload"
    }
    return try HTTPError(status, message: message).response(from: request, context: context)
  }
}

extension S3Error: HTTPResponseError {
  var status: HTTPResponse.Status {
    switch self {
    case .missingObject, .uploadMismatch: .conflict
    default: .badGateway
    }
  }

  func response(from request: Request, context: some RequestContext) throws -> Response {
    let message: String
    switch self {
    case .missingObject: message = "Upload is not available"
    case .uploadMismatch: message = "Upload checksum, size or object state does not match"
    default: message = "Storage request failed"
    }
    return try HTTPError(status, message: message).response(from: request, context: context)
  }
}
