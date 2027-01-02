import Foundation
import Hummingbird
import ViinoviAdapters
import ViinoviCore

struct API: Sendable {
  let repository: SQLiteArtifactRepository
  let storage: S3ArtifactStorage
  let catalog: ArtifactCatalog
  let grace: Int
  let worker: WorkflowWorker

  func uploads(_ context: APIContext) -> ArtifactUploads {
    ArtifactUploads(storage: storage, repository: repository.scoped(to: context.owner))
  }
}

extension APIContext {
  func identifier() throws -> UUID {
    guard let id = UUID(uuidString: try parameters.require("id")) else {
      throw HTTPError(.badRequest)
    }
    return id
  }

  func assetID() throws -> ArtifactID { ArtifactID(try identifier()) }
}

extension Request {
  func page() throws -> Page {
    let query = uri.queryParameters
    guard let limit = Int(query["limit"] ?? "50"), (1...100).contains(limit),
      let before = Int64(query["cursor"] ?? Substring(String(Int64.max))), before > 0
    else { throw HTTPError(.badRequest) }
    return Page(before: before, limit: limit)
  }

  func filter(_ key: String) throws -> UUID? {
    guard let value = uri.queryParameters[Substring(key)] else { return nil }
    guard let id = UUID(uuidString: String(value)) else { throw HTTPError(.badRequest) }
    return id
  }
}

struct JSONResponse<Value: Encodable & Sendable>: ResponseEncodable {
  let value: Value

  func encode(to encoder: any Encoder) throws {
    try value.encode(to: encoder)
  }
}

extension APIError: HTTPResponseError {
  package var status: HTTPResponse.Status {
    switch self {
    case .missing: .notFound
    case .conflict: .conflict
    case .invalid: .unprocessableContent
    case .unavailable: .serviceUnavailable
    }
  }

  package func response(from request: Request, context: some RequestContext) throws -> Response {
    try HTTPError(status).response(from: request, context: context)
  }
}
