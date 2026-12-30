import Foundation
import Testing

@testable import Viinovi

@Suite("Pkl workflows")
struct WorkflowTests {
  private typealias Endpoint = WorkflowDefinition.Endpoint
  private typealias Edge = WorkflowDefinition.Edge
  private typealias Port = WorkflowDefinition.Port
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
    #expect(workflow.header.id == "sequence-summary")
    #expect(workflow.header.schemaVersion == 1)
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

  @Test func rejectsInvalidEntrypoints() throws {
    let invalid: [WorkflowDefinition.Entrypoint] = [
      .init(), .init(command: []), .init(command: [" "]), .init(command: ["echo", "a\0b"]),
      .init(script: " "), .init(script: "echo hi", file: "clean.sh"),
      .init(file: "../clean.sh"), .init(file: "/tmp/clean.sh"),
      .init(command: ["echo"], interpreter: "/bin/sh"),
    ]
    for entrypoint in invalid {
      let step = WorkflowDefinition.Step(
        microVM: "analysis", entrypoint: entrypoint, inputs: [:], outputs: [:])
      let workflow = WorkflowDefinition(
        header: header, inputs: [:], outputs: [:], microVMs: microVMs,
        steps: ["clean": step], edges: [])
      #expect(throws: ValidationError.invalidEntrypoint("clean")) { try workflow.validate() }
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

  private let file = Port(format: "fasta", fingerprint: nil)
  private let microVMs: [String: WorkflowDefinition.MicroVM] = ["analysis": .image("analysis.img")]
  private let header = WorkflowDefinition.Header(
    schemaVersion: 1, id: "example", name: "Example", description: nil)

  private func graph(
    _ edges: [Edge], source: Port? = nil, target: Port? = nil
  ) -> WorkflowDefinition {
    let clean = WorkflowDefinition.Step(
      microVM: "analysis", entrypoint: .init(command: ["true"]), inputs: ["input": target ?? file],
      outputs: ["data": file])
    return WorkflowDefinition(
      header: header, inputs: ["raw": source ?? file], outputs: ["result": file],
      microVMs: microVMs, steps: ["clean": clean], edges: edges)
  }

  @Test func requiresOneSourcePerDestination() {
    let input = edge("workflow", "raw", "clean", "input")
    let output = edge("clean", "data", "workflow", "result")
    let other = edge("workflow", "raw", "workflow", "result")
    #expect(throws: ValidationError.missingSource(input.destination)) {
      try graph([output]).validate()
    }
    #expect(throws: ValidationError.missingSource(output.destination)) {
      try graph([input]).validate()
    }
    #expect(throws: ValidationError.duplicate(input)) {
      try graph([input, input, output]).validate()
    }
    #expect(throws: ValidationError.competingSources(output.destination)) {
      try graph([input, output, other]).validate()
    }
  }

  @Test func rejectsUnknownAndReversedEndpoints() {
    let unknown = edge("missing", "data", "clean", "input")
    let reversed = edge("clean", "input", "workflow", "raw")
    let wrongBoundary = edge("clean", "data", "workflow", "raw")
    #expect(throws: ValidationError.unknownSource(unknown.source)) {
      try graph([unknown]).validate()
    }
    #expect(throws: ValidationError.unknownSource(reversed.source)) {
      try graph([reversed]).validate()
    }
    #expect(throws: ValidationError.unknownDestination(wrongBoundary.destination)) {
      try graph([wrongBoundary]).validate()
    }
  }

  @Test func checksFileContracts() throws {
    let input = edge("workflow", "raw", "clean", "input")
    let output = edge("clean", "data", "workflow", "result")
    let required = Port(
      format: "fasta", fingerprint: .init(algorithm: "structural", schemaVersion: 1))
    let other = Port(
      format: "fasta", fingerprint: .init(algorithm: "order-independent", schemaVersion: 1))
    try graph([input, output], source: required).validate()
    #expect(throws: ValidationError.formatMismatch(input)) {
      try graph([input, output], source: Port(format: "csv", fingerprint: nil)).validate()
    }
    #expect(throws: ValidationError.profileMismatch(input)) {
      try graph([input, output], target: required).validate()
    }
    #expect(throws: ValidationError.profileMismatch(input)) {
      try graph([input, output], source: other, target: required).validate()
    }
  }

  @Test func rejectsReservedStep() {
    let step = WorkflowDefinition.Step(
      microVM: "analysis", entrypoint: .init(command: ["true"]), inputs: [:], outputs: [:])
    let workflow = WorkflowDefinition(
      header: header, inputs: [:], outputs: [:], microVMs: microVMs,
      steps: ["workflow": step], edges: [])
    #expect(throws: ValidationError.reservedStep) { try workflow.validate() }
  }

  @Test func validatesFileSelectorsBeforeExecution() {
    let invalid = Port(format: "json", fingerprint: nil, glob: "../outside.json")
    let step = WorkflowDefinition.Step(
      microVM: "analysis", entrypoint: .init(command: ["true"]), inputs: [:],
      outputs: ["data": invalid])
    let workflow = WorkflowDefinition(
      header: header, inputs: [:], outputs: [:], microVMs: microVMs,
      steps: ["clean": step], edges: [])
    #expect(throws: ValidationError.invalidSelector(Endpoint(node: "clean", port: "data"))) {
      try workflow.validate()
    }
    let input = WorkflowDefinition.Step(
      microVM: "analysis", entrypoint: .init(command: ["true"]), inputs: ["../data": file],
      outputs: [:])
    let unsafe = WorkflowDefinition(
      header: header, inputs: [:], outputs: [:], microVMs: microVMs,
      steps: ["clean": input], edges: [])
    #expect(throws: ValidationError.invalidSelector(Endpoint(node: "clean", port: "../data"))) {
      try unsafe.validate()
    }
  }

  @Test func reportsOnlyStepsInTheCycle() {
    let step = WorkflowDefinition.Step(
      microVM: "analysis", entrypoint: .init(command: ["true"]), inputs: ["input": file],
      outputs: ["data": file])
    let workflow = WorkflowDefinition(
      header: header, inputs: [:], outputs: [:], microVMs: microVMs,
      steps: ["a": step, "b": step, "c": step],
      edges: [
        edge("c", "data", "a", "input"),
        edge("b", "data", "c", "input"),
        edge("c", "data", "b", "input"),
      ])
    #expect(throws: ValidationError.cycle(["b", "c", "b"])) { try workflow.validate() }
    let loop = edge("clean", "data", "clean", "input")
    let output = edge("clean", "data", "workflow", "result")
    #expect(throws: ValidationError.cycle(["clean", "clean"])) {
      try graph([loop, output]).validate()
    }
  }
}
