import Foundation
import Hummingbird
import ViinoviAdapters
import ViinoviCore

private struct BundleRequest: Decodable {
  let entrypoint: String
  let files: [String: String]

  func load() async throws -> Revision {
    guard files[entrypoint] != nil, entrypoint.hasSuffix(".pkl"),
      files.keys.allSatisfy(OutputSelector.isSafePath)
    else { throw APIError.invalid }
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("viinovi-workflow-\(UUID())", isDirectory: true)
    let manager = FileManager.default
    try manager.createDirectory(
      at: root, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    defer { try? manager.removeItem(at: root) }
    do {
      for (path, content) in files {
        let destination = root.appendingPathComponent(path)
        try manager.createDirectory(
          at: destination.deletingLastPathComponent(),
          withIntermediateDirectories: true)
        try Data(content.utf8).write(to: destination, options: .withoutOverwriting)
      }
      let module = root.appendingPathComponent(entrypoint)
      let definition = try await WorkflowDefinition.load(path: module.path, root: root.path)
      return Revision(
        definition: definition, programs: try await definition.resolvePrograms(at: module))
    } catch { throw APIError.invalid }
  }
}

private struct Submission: ResponseEncodable {
  let workflowID: UUID
  let jobs: [String: UUID]
}

private struct Start: Decodable {
  let inputs: [String: [String: UUID]]
}

private struct ResultResponse<Value: Encodable & Sendable>: Encodable, Sendable {
  let result: Value
  let assets: [String: AssetSnapshot]
}

extension API {
  func addWorkflowRoutes(to router: Router<APIContext>) {
    router.post("workflows") { request, context in
      let bundle = try await request.decode(as: BundleRequest.self, context: context)
      let revision = try await bundle.load()
      try await repository.scoped(to: context.owner).submit(revision)
      return EditedResponse(
        status: .created,
        response: Submission(workflowID: revision.workflowID, jobs: revision.jobs))
    }
    router.get("workflows") { request, context in
      JSONResponse(
        value: try await repository.scoped(to: context.owner).workflows(page: request.page()))
    }
    router.get("workflows/:id") { _, context in
      JSONResponse(
        value: try await repository.scoped(to: context.owner).revision(context.identifier()))
    }
    router.get("jobs") { request, context in
      JSONResponse(
        value: try await repository.scoped(to: context.owner).jobs(
          workflow: request.filter("workflowID"), page: request.page()))
    }
    router.get("jobs/:id") { _, context in
      JSONResponse(value: try await repository.scoped(to: context.owner).job(context.identifier()))
    }
    router.post("workflows/:id/runs") { request, context in
      try await start(request, context: context, target: nil)
    }
    router.post("jobs/:id/runs") { request, context in
      try await start(request, context: context, target: context.identifier())
    }
    addHistoryRoutes(to: router)
    addEventRoutes(to: router)
  }

  private func addHistoryRoutes(to router: Router<APIContext>) {
    router.get("runs") { request, context in
      let status = request.uri.queryParameters["status"].map(String.init)
      return JSONResponse(
        value: try await repository.scoped(to: context.owner).runs(
          workflow: request.filter("workflowID"), target: request.filter("targetJobID"),
          status: status, page: request.page()))
    }
    router.get("runs/:id") { _, context in
      JSONResponse(
        value: try await repository.scoped(to: context.owner).runReport(context.identifier()))
    }
    router.get("jobs/:id/runs") { request, context in
      let status = request.uri.queryParameters["status"].map(String.init)
      return JSONResponse(
        value: try await repository.scoped(to: context.owner).executions(
          job: context.identifier(), status: status, page: request.page()))
    }
    router.get("job-runs/:id") { _, context in
      JSONResponse(
        value: try await repository.scoped(to: context.owner).executionReport(context.identifier()))
    }
    router.get("runs/:id/result") { _, context in
      let repo = repository.scoped(to: context.owner)
      let result = try await repo.result(context.identifier(), execution: false, as: RunResult.self)
      let files = [result.inputs, result.outputs] + result.steps.values.map(\.outputs)
      return JSONResponse(
        value: ResultResponse(result: result, assets: try await availability(files, repo)))
    }
    router.get("job-runs/:id/result") { _, context in
      let repo = repository.scoped(to: context.owner)
      let result = try await repo.result(
        context.identifier(), execution: true, as: WorkflowRun.Step.self)
      let files = [result.inputs.mapValues(\.files), result.outputs]
      return JSONResponse(
        value: ResultResponse(result: result, assets: try await availability(files, repo)))
    }
    router.delete("runs/:id") { _, context in
      try await worker.cancel(context.identifier(), owner: context.owner, execution: false)
      return HTTPResponse.Status.noContent
    }
    router.delete("job-runs/:id") { _, context in
      try await worker.cancel(context.identifier(), owner: context.owner, execution: true)
      return HTTPResponse.Status.noContent
    }
  }

  private func start(
    _ request: Request, context: APIContext, target: UUID?
  ) async throws -> EditedResponse<JSONResponse<RunReceipt>> {
    let revision = try await repository.scoped(to: context.owner).revision(
      context.identifier(), job: target != nil)
    let input = try await request.decode(as: Start.self, context: context)
    let files = input.inputs.mapValues { $0.mapValues(ArtifactID.init) }
    do {
      let receipt = try await worker.submit(
        revision, owner: context.owner, target: target, inputs: files)
      return EditedResponse(status: .accepted, response: JSONResponse(value: receipt))
    } catch is WorkflowError { throw APIError.invalid }
  }

  private func availability(
    _ files: [PortFiles<WorkflowFile>], _ repo: SQLiteArtifactRepository
  ) async throws -> [String: AssetSnapshot] {
    let ids = Set(files.flatMap { $0.values.flatMap { $0.values.map { $0.handle.id } } })
    var result: [String: AssetSnapshot] = [:]
    for id in ids { result[id.rawValue.uuidString] = try await repo.asset(id) }
    return result
  }
}
