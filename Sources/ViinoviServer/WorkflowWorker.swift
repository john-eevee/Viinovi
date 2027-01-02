import Foundation
import ServiceLifecycle
import ViinoviAdapters
import ViinoviCore

actor WorkflowWorker: Service {
  private let repository: SQLiteArtifactRepository
  private let storage: S3ArtifactStorage
  private let catalog: ArtifactCatalog
  private let runner: RunnerConfiguration?
  private let executor: (any WorkflowStepExecutor)?
  private let wakeup = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
  private struct Outcome: Sendable {
    var step: WorkflowRun.Step?
    var result: RunResult?
    var detail: String?
  }

  private var active: (work: Work, task: Task<Outcome, Never>)?

  init(
    repository: SQLiteArtifactRepository, storage: S3ArtifactStorage, catalog: ArtifactCatalog,
    runner: RunnerConfiguration?, executor: (any WorkflowStepExecutor)?
  ) {
    self.repository = repository
    self.storage = storage
    self.catalog = catalog
    self.runner = runner
    self.executor = executor
  }

  private func orchestrator(_ revision: Revision, owner: String) throws -> WorkflowOrchestrator {
    let uploads = ArtifactUploads(storage: storage, repository: repository.scoped(to: owner))
    guard let executor = try executor ?? runner?.executor(transfer: uploads) else {
      throw APIError.unavailable
    }
    return WorkflowOrchestrator(
      workflow: revision.definition, programs: revision.programs,
      artifacts: catalog, uploads: uploads, executor: executor)
  }

  func submit(
    _ revision: Revision, owner: String, target: UUID?, inputs: PortFiles<ArtifactID>
  ) async throws -> RunReceipt {
    let selected = try revision.selection(target: target)
    let orchestrator = try orchestrator(revision, owner: owner)
    let ports = revision.inputPorts(for: selected, target: target)
    try orchestrator.validateBindings(inputs, ports: ports)
    for name in selected {
      guard let step = revision.definition.steps[name],
        let source = revision.definition.microVMs[step.microVM]
      else { throw APIError.invalid }
      try runner?.check(source)
    }
    let receipt = try await repository.scoped(to: owner).enqueue(
      revision: revision, target: target, selected: selected, inputs: inputs)
    wakeup.continuation.yield()
    return receipt
  }

  func cancel(_ id: UUID, owner: String, execution: Bool) async throws {
    let run = try await repository.scoped(to: owner).cancelRun(id, execution: execution)
    guard let active, active.work.run.uuidString == run,
      !execution || active.work.execution == id
    else { return }
    active.task.cancel()
  }

  func run() async throws {
    let descriptor = try repository.workerLock()
    defer { close(descriptor) }
    try await repository.recoverWork()
    wakeup.continuation.yield()
    do {
      try await cancelWhenGracefulShutdown {
        try await self.drain()
      }
    } catch is CancellationError { return }
  }

  private func drain() async throws {
    for await _ in wakeup.stream {
      while !Task.isCancelled, let work = try await repository.claimWork() {
        let task = Task { await execute(work) }
        active = (work, task)
        defer { active = nil }
        let outcome = await withTaskCancellationHandler {
          await task.value
        } onCancel: {
          task.cancel()
        }
        // A cancelled child cannot reliably commit through a cancellable SQLite write.
        // The parent owns settlement and the repository fences already-cancelled jobs.
        try await repository.complete(
          work, step: outcome.step, result: outcome.result,
          detail: outcome.detail)
      }
    }
  }

  private func execute(_ work: Work) async -> Outcome {
    var step: WorkflowRun.Step?
    var result: RunResult?
    var detail: String?
    do {
      try Task.checkCancellation()
      let orchestrator = try orchestrator(work.revision, owner: work.owner)
      let edges = work.revision.definition.edges.filter { $0.destination.node == work.name }
      let needed =
        work.isLast
        ? Set(work.inputs.keys)
        : Set(
          edges.filter { $0.source.node == "workflow" }.map { $0.source.port })
      let missing = needed.subtracting(work.bound.keys)
      let new = try await orchestrator.bindInputs(
        work.inputs.filter { missing.contains($0.key) }, ports: missing)
      let bound = work.bound.merging(new) { original, _ in original }
      var completed = work.completed
      if let name = work.name {
        var handoffs: [String: WorkflowHandoff] = [:]
        for edge in edges {
          let source = edge.source
          let files =
            source.node == "workflow"
            ? bound[source.port] : completed[source.node]?.outputs[source.port]
          guard let files else { throw WorkflowError.missingDependency }
          handoffs[edge.destination.port] = WorkflowHandoff(
            source: source, destination: edge.destination, files: files)
        }
        try await repository.recordInputs(work, bound: bound, incoming: handoffs)
        step = try await orchestrator.runStep(
          runID: work.run, name: name, inputs: handoffs)
        completed[name] = step
      }
      if work.isLast {
        let target = work.revision.jobs.first { $0.value == work.target }?.key
        result = try orchestrator.finish(inputs: bound, steps: completed, target: target)
      }
    } catch {
      detail = error is CancellationError ? "Interrupted" : String(describing: error)
    }
    return Outcome(step: step, result: result, detail: detail)
  }
}
