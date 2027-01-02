import Foundation
import Hummingbird
import ViinoviAdapters
import ViinoviCore

private struct Deletion: ResponseEncodable {
  let deleteAfter: Date
}

private struct Link: Decodable {
  let historicalID: UUID
}

private struct Match: Encodable {
  let historicalID: UUID
  let kind: String
}

extension API {
  func addAssetRoutes(to router: Router<APIContext>) {
    router.get("artifacts") { request, context in
      let query = request.uri.queryParameters
      let digest = try query["sha256"].map { value -> Data in
        guard value.utf8.count == 64, value.allSatisfy({ $0.isHexDigit && $0.isASCII })
        else { throw HTTPError(.badRequest) }
        var bytes = Data()
        for index in stride(from: 0, to: 64, by: 2) {
          guard let byte = UInt8(value.dropFirst(index).prefix(2), radix: 16)
          else { throw HTTPError(.badRequest) }
          bytes.append(byte)
        }
        return bytes
      }
      let list = try await repository.scoped(to: context.owner).assets(
        state: String(query["state"] ?? "active"), digest: digest, page: request.page())
      return JSONResponse(value: list)
    }
    router.get("artifacts/:id") { _, context in
      JSONResponse(value: try await repository.scoped(to: context.owner).asset(context.assetID()))
    }
    router.get("artifacts/:id/content") { _, context in
      let id = try context.assetID()
      try await repository.scoped(to: context.owner).requireAsset(id)
      let file = try await catalog.fetch(id)
      let body = ResponseBody { writer in
        defer { try? file.discard() }
        let stream = try await FileIO().loadFile(path: file.fileURL.path, context: context)
        try await stream.write(writer)
      }
      return Response(
        status: .ok,
        headers: [
          .contentType: "application/octet-stream", .contentDisposition: "attachment",
        ], body: body)
    }
    router.post("artifacts/:id/checksum") { _, context in
      let id = try context.assetID()
      try await repository.scoped(to: context.owner).requireAsset(id)
      return JSONResponse(value: try await catalog.checksum(id))
    }
    router.delete("artifacts/:id") { _, context in
      let deadline = try await repository.scoped(to: context.owner).scheduleDeletion(
        context.assetID(), grace: grace)
      return EditedResponse(status: .accepted, response: Deletion(deleteAfter: deadline))
    }
    router.post("artifacts/:id/restore") { _, context in
      try await repository.scoped(to: context.owner).restore(context.assetID())
      return HTTPResponse.Status.noContent
    }
    addLinkRoutes(to: router)
  }

  private func addLinkRoutes(to router: Router<APIContext>) {
    router.get("artifacts/:id/usage") { request, context in
      let repo = repository.scoped(to: context.owner)
      let asset = try await repo.asset(context.assetID())
      let usage = try await repo.usage(context.assetID(), page: request.page())
      return JSONResponse(value: Usage(asset: asset, usage: usage))
    }
    router.get("artifacts/:id/matches") { request, context in
      let repo = repository.scoped(to: context.owner)
      let id = try context.assetID()
      let current = try await repo.asset(id).record
      let page = try request.page()
      let candidates = try await repo.historicalAssets(id, page: page)
      var matches: [Match] = []
      for (_, old) in candidates.prefix(page.limit) {
        if let kind = try await match(current, old) {
          matches.append(Match(historicalID: old.id.rawValue, kind: kind))
        }
      }
      let next = candidates.count > page.limit ? candidates[page.limit - 1].0 : nil
      return JSONResponse(value: Matches(items: matches, nextCursor: next))
    }
    router.post("artifacts/:id/links") { request, context in
      let repo = repository.scoped(to: context.owner)
      let current = try await repo.asset(context.assetID())
      let link = try await request.decode(as: Link.self, context: context)
      let old = try await repo.asset(ArtifactID(link.historicalID))
      guard current.state == "active", old.state == "deleted",
        try await match(current.record, old.record) == "structural"
      else { throw APIError.conflict }
      try await repo.link(old.record.id, to: current.record.id)
      return HTTPResponse.Status.noContent
    }
  }

  private func match(_ current: ArtifactRecord, _ old: ArtifactRecord) async throws -> String? {
    guard !current.integrity.isInvalidated, !old.integrity.isInvalidated else { return nil }
    let source = current.handle.blob
    let historical = old.handle.blob
    if source.digest == historical.digest && source.byteCount == historical.byteCount {
      return "exact"
    }
    guard let first = current.fingerprint, let second = old.fingerprint,
      first.profile == second.profile
    else { return nil }
    let root = try await catalog.structuralRoot(first)
    return try await catalog.structuralRoot(second) == root ? "structural" : nil
  }
}

private struct Matches: Encodable {
  let items: [Match]
  let nextCursor: Int64?
}

private struct Usage: Encodable {
  let asset: AssetSnapshot
  let usage: Listing<AssetUsage>
}
