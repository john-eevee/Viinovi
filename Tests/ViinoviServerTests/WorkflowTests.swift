import Foundation
import Testing
import ViinoviWorkflow

@testable import ViinoviAdapters
@testable import ViinoviCore

@Suite("Pkl workflows")
struct WorkflowTests {
  private typealias Endpoint = WorkflowDefinition.Endpoint
  private typealias Edge = WorkflowDefinition.Edge
  private typealias ValidationError = WorkflowDefinition.ValidationError

  private let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

  private func edge(_ source: String, _ output: String, _ target: String, _ input: String) -> Edge {
    Edge(
      source: Endpoint(node: source, port: output),
      destination: Endpoint(node: target, port: input))
  }

  @Test func loadsExample() async throws {
    let workflow = try await WorkflowDefinition.load(
      path: root.appendingPathComponent("Examples/workflow.pkl").path)
    #expect(workflow.workflow.id == "sequence-summary")
    #expect(workflow.workflow.name == "Sequence summary")
    #expect(workflow.workflow.schemaVersion == 1)
    #expect(
      workflow.workflow.description
        == "Clean a FASTA file and combine the sequences with their statistics.")
    #expect(workflow.workflow.author == "The Viinovi Authors")
    #expect(workflow.workflow.license == "FUNR v1.0")
    #expect(
      workflow.workflow.url == "https://github.com/viinovi/viinovi/blob/main/Examples/workflow.pkl")
    #expect(workflow.workflow.version == "1.0.0")
    #expect(workflow.microVMs["analysis"] == .image("images/analysis.img"))
    #expect(workflow.microVMs["reporting"] == .build("build/reporting.pkl"))
    #expect(workflow.steps["clean"]?.microVM == "analysis")
    #expect(workflow.steps["stats"]?.microVM == "analysis")
    #expect(workflow.steps["report"]?.microVM == "reporting")
    #expect(workflow.steps["clean"]?.entrypoint.file == "clean.sh")
    #expect(workflow.steps["stats"]?.entrypoint.script?.contains("\n") == false)
    #expect(workflow.steps["report"]?.entrypoint.script?.contains("\n") == true)
    #expect(
      workflow.inputs["raw"]?.profile
        == FingerprintProfile(
          format: "fasta", algorithm: "order-independent", schemaVersion: 1))
    #expect(workflow.outputs["summary"]?.format == "json")
    #expect(workflow.steps["report"]?.inputs["table"]?.format == "csv")
    #expect(workflow.steps["report"]?.outputs["summary"]?.glob == "results/*.json")
    #expect(
      workflow.edges == [
        edge("workflow", "raw", "clean", "raw"),
        edge("clean", "data", "stats", "data"),
        edge("clean", "data", "report", "data"),
        edge("stats", "table", "report", "table"),
        edge("report", "summary", "workflow", "summary"),
      ])
  }

  @Test func packagedSchemaMatchesLocalGraphs() async throws {
    let directory = root.appendingPathComponent(".build/" + UUID().uuidString)
    let cache = directory.appendingPathComponent("cache").path
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.currentDirectoryURL = root
    process.arguments = [
      "pkl", "project", "package", "--install", "--skip-publish-check",
      "--cache-dir", cache, "--output-path", directory.path, "Config/workflow",
    ]
    try process.run()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)

    let uri = WorkflowDefinition.schemaURI
    let path = directory.appendingPathComponent("example.pkl")
    for example in ["Examples/workflow.pkl", "Tests/Fixtures/alignment.pkl"] {
      let local = root.appendingPathComponent(example)
      let text = try String(contentsOf: local, encoding: .utf8)
      let body = try #require(text.firstIndex(of: "\n"))
      let packaged = "amends \"\(uri)\"" + text[body...]
      try packaged.write(to: path, atomically: true, encoding: .utf8)
      let expected = try await WorkflowDefinition.load(path: local.path)
      let actual = try await WorkflowDefinition.load(path: path.path, cacheDir: cache)
      #expect(actual == expected)
    }

    try await rejectUnapprovedModules(at: path, cache: cache)
  }

  private func rejectUnapprovedModules(at path: URL, cache: String) async throws {
    let text = try String(contentsOf: path, encoding: .utf8)
    let uri = WorkflowDefinition.schemaURI
    let unpinned = try #require(uri.components(separatedBy: "::sha256:").first)
    let pin = try #require(uri.components(separatedBy: "::sha256:").last)
    let wrongPin = (pin.hasPrefix("0") ? "1" : "0") + pin.dropFirst()
    let denied = [
      unpinned + "::sha256:" + wrongPin,
      uri.replacingOccurrences(of: "viinovi/workflow", with: "viinovi/other"),
      uri.replacingOccurrences(of: "0.1.0", with: "0.1.1"),
      unpinned + "#/Workflow.pkl",
      uri + ".other",
      "https://github.com/viinovi/workflow/Workflow.pkl",
    ]
    for reference in denied {
      let modified = text.replacingOccurrences(of: uri, with: reference)
      try modified.write(to: path, atomically: true, encoding: .utf8)
      await #expect(throws: (any Error).self) {
        try await WorkflowDefinition.load(path: path.path, cacheDir: cache)
      }
    }
    for extra in ["workflow { schemaVersion = 2 }", "workflow { author = read(\"env:HOME\") }"] {
      let modified = text + "\n" + extra
      try modified.write(to: path, atomically: true, encoding: .utf8)
      await #expect(throws: (any Error).self) {
        try await WorkflowDefinition.load(path: path.path, cacheDir: cache)
      }
    }
  }

  @Test func loadsPartialMetadata() async throws {
    let definition = try await WorkflowDefinition.load(
      path: root.appendingPathComponent("Tests/Fixtures/partial-metadata.pkl").path)
    #expect(definition.workflow.author == "Alignment team")
    #expect(definition.workflow.version == "2026.04")
    #expect(definition.workflow.license == nil)
    #expect(definition.workflow.url == nil)
  }

  @Test func defaultsOmittedMetadataToNil() async throws {
    let definition = try await WorkflowDefinition.load(
      path: root.appendingPathComponent("Tests/Fixtures/alignment.pkl").path)
    #expect(definition.workflow.description == nil)
    #expect(definition.workflow.author == nil)
    #expect(definition.workflow.license == nil)
    #expect(definition.workflow.url == nil)
    #expect(definition.workflow.version == nil)
  }

  @Test(arguments: [
    "malformed-workflow.pkl", "unsupported-workflow.pkl", "duplicate-step.pkl",
    "missing-vm-source.pkl", "conflicting-vm-sources.pkl", "blank-vm-path.pkl",
    "missing-step-vm.pkl", "workflow-without-vms.pkl",
  ])
  func rejectsInvalidPkl(_ name: String) async {
    await #expect(throws: (any Error).self) {
      try await WorkflowDefinition.load(
        path: root.appendingPathComponent("Tests/Fixtures/\(name)").path)
    }
  }

  @Test func rejectsUnknownMicroVM() async {
    await #expect(throws: ValidationError.unknownMicroVM(step: "clean", name: "missing")) {
      try await WorkflowDefinition.load(
        path: root.appendingPathComponent("Tests/Fixtures/unknown-vm.pkl").path)
    }
  }

  @Test func rejectsUnsupportedProfile() async {
    let output = Endpoint(node: "report", port: "summary")
    await #expect(throws: ValidationError.unsupportedProfile(output)) {
      try await WorkflowDefinition.load(
        path: root.appendingPathComponent("Tests/Fixtures/unsupported-profile.pkl").path)
    }
  }

  @Test func resolvesScriptFilesWithinWorkflowDirectory() async throws {
    let entry = WorkflowDefinition.Entrypoint(file: "Examples/clean.sh", interpreter: "/bin/bash")
    let program = try await entry.resolve(in: root, step: "clean")
    let source = try String(
      contentsOf: root.appendingPathComponent("Examples/clean.sh"), encoding: .utf8)
    #expect(program == .script(source, interpreter: "/bin/bash"))
    let link = root.appendingPathComponent(".build").appendingPathComponent(UUID().uuidString)
    try FileManager.default.createSymbolicLink(
      at: link, withDestinationURL: root.appendingPathComponent("Examples"))
    defer { try? FileManager.default.removeItem(at: link) }
    let throughLink = WorkflowDefinition.Entrypoint(
      file: ".build/\(link.lastPathComponent)/clean.sh")
    await #expect(throws: ValidationError.invalidEntrypoint("clean")) {
      try await throughLink.resolve(in: root, step: "clean")
    }
  }

}
