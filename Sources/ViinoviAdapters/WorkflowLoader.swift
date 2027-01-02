import Foundation
import ViinoviCore
import ViinoviWorkflow

import _NIOFileSystem

extension WorkflowDefinition.Entrypoint {
  func resolve(in directory: URL, step: String) async throws -> GuestProgram {
    if let command { return .command(command) }
    if let script { return .script(script, interpreter: interpreter) }
    guard let file, OutputSelector.isSafePath(file) else {
      throw WorkflowDefinition.ValidationError.invalidEntrypoint(step)
    }
    var path = directory
    let components = file.split(separator: "/")
    for (index, component) in components.enumerated() {
      path.appendPathComponent(String(component))
      let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
      let expected: FileAttributeType =
        index == components.count - 1 ? .typeRegular : .typeDirectory
      guard attributes[.type] as? FileAttributeType == expected else {
        throw WorkflowDefinition.ValidationError.invalidEntrypoint(step)
      }
    }
    let bytes = try await FileSystem.shared.withFileHandle(
      forReadingAt: FilePath(path.path), options: .init(followSymbolicLinks: false)
    ) { handle in
      try await handle.readToEnd(maximumSizeAllowed: .mebibytes(1))
    }
    guard let source = String(bytes: bytes.readableBytesView, encoding: .utf8), validText(source)
    else { throw WorkflowDefinition.ValidationError.invalidEntrypoint(step) }
    return .script(source, interpreter: interpreter)
  }
}

extension WorkflowOrchestrator {
  package init(
    path: String, artifacts: any WorkflowArtifacts, uploads: any WorkflowUploads,
    executor: any WorkflowStepExecutor
  ) async throws {
    let definition = try await WorkflowDefinition.load(path: path)
    let resolved = try await definition.resolvePrograms(at: URL(fileURLWithPath: path))
    self.init(
      workflow: definition, programs: resolved, artifacts: artifacts, uploads: uploads,
      executor: executor)
  }
}

extension WorkflowDefinition {
  package func resolvePrograms(at path: URL) async throws -> [String: GuestProgram] {
    let directory = path.deletingLastPathComponent()
    var resolved: [String: GuestProgram] = [:]
    for (name, step) in steps {
      resolved[name] = try await step.entrypoint.resolve(in: directory, step: name)
    }
    return resolved
  }
}
