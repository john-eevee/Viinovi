import Foundation
import Testing

@testable import ViinoviCore

@Suite("Workflow validation")
struct WorkflowValidationTests {
  private typealias Endpoint = WorkflowDefinition.Endpoint
  private typealias Edge = WorkflowDefinition.Edge
  private typealias Port = WorkflowDefinition.Port
  private typealias ValidationError = WorkflowDefinition.ValidationError

  private func edge(_ source: String, _ output: String, _ target: String, _ input: String) -> Edge {
    Edge(
      source: Endpoint(node: source, port: output),
      destination: Endpoint(node: target, port: input))
  }

  private let file = Port(format: "fasta", fingerprint: nil)
  private let microVMs: [String: WorkflowDefinition.MicroVM] = ["analysis": .image("analysis.img")]
  private let metadata = WorkflowDefinition.Metadata(
    schemaVersion: 1, id: "example", name: "Example", description: nil,
    author: nil, license: nil, url: nil, version: nil)

  private func graph(
    _ edges: [Edge], source: Port? = nil, target: Port? = nil
  ) -> WorkflowDefinition {
    let clean = WorkflowDefinition.Step(
      microVM: "analysis", entrypoint: .init(command: ["true"]), inputs: ["input": target ?? file],
      outputs: ["data": file])
    return WorkflowDefinition(
      workflow: metadata, inputs: ["raw": source ?? file], outputs: ["result": file],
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
      workflow: metadata, inputs: [:], outputs: [:], microVMs: microVMs,
      steps: ["workflow": step], edges: [])
    #expect(throws: ValidationError.reservedStep) { try workflow.validate() }
  }

  @Test func validatesFileSelectorsBeforeExecution() {
    let invalid = Port(format: "json", fingerprint: nil, glob: "../outside.json")
    let step = WorkflowDefinition.Step(
      microVM: "analysis", entrypoint: .init(command: ["true"]), inputs: [:],
      outputs: ["data": invalid])
    let workflow = WorkflowDefinition(
      workflow: metadata, inputs: [:], outputs: [:], microVMs: microVMs,
      steps: ["clean": step], edges: [])
    #expect(throws: ValidationError.invalidSelector(Endpoint(node: "clean", port: "data"))) {
      try workflow.validate()
    }
    let input = WorkflowDefinition.Step(
      microVM: "analysis", entrypoint: .init(command: ["true"]), inputs: ["../data": file],
      outputs: [:])
    let unsafe = WorkflowDefinition(
      workflow: metadata, inputs: [:], outputs: [:], microVMs: microVMs,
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
      workflow: metadata, inputs: [:], outputs: [:], microVMs: microVMs,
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
        workflow: metadata, inputs: [:], outputs: [:], microVMs: microVMs,
        steps: ["clean": step], edges: [])
      #expect(throws: ValidationError.invalidEntrypoint("clean")) { try workflow.validate() }
    }
  }

}
