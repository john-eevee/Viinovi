import Crypto
import Foundation
import Testing

@testable import Stemma

private struct FileGuest: VMImageResolver, VirtioFSLauncher, WorkflowFileTransfer {
  let operation: @Sendable (VMRequest) async throws -> Void

  func resolve(_ source: WorkflowDefinition.MicroVM) throws -> BootImage {
    guard source == .build("recipe") else { throw VirtioFSError.invalidImage }
    return .rawDisk(URL(fileURLWithPath: "/image"))
  }

  func run(_ request: VMRequest) async throws { try await operation(request) }

  func upload(_ file: URL, size: UInt64, grant: UploadGrant) throws {
    #expect(try Data(contentsOf: file) == Data("result".utf8))
    #expect(size == 6)
  }
}

@Suite("virtiofs file exchange")
struct VirtioFSTests {
  private let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent(".build").appendingPathComponent(UUID().uuidString)

  private func executor(
    _ operation: @escaping @Sendable (VMRequest) async throws -> Void
  ) throws -> VirtioFSExecutor {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    let guest = FileGuest(operation: operation)
    return VirtioFSExecutor(root: root, resolver: guest, launcher: guest, transfer: guest)
  }

  private func checkCleanup() throws {
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    try FileManager.default.removeItem(at: root)
  }

  @Test(arguments: [
    "", " ", "/absolute", "./file", "../file", "results/../file", "a//b", "a/",
    "**/file", "a/**.csv", "a*/file", "a?/file", "a/\0b",
  ])
  func rejectsUnsafeGlob(_ glob: String) {
    #expect(OutputSelector(port: "data", glob: glob) == nil)
  }

  @Test func matchesOnlyTheFinalFilename() throws {
    let literal = try #require(OutputSelector(port: "a*.txt", glob: nil))
    #expect(literal.matches("a*.txt"))
    #expect(!literal.matches("abc.txt"))
    let pattern = try #require(OutputSelector(port: "data", glob: "results/a?*.csv"))
    #expect(pattern.matches("a1.csv"))
    #expect(pattern.matches("a123.csv"))
    #expect(!pattern.matches("a.csv"))
    #expect(!pattern.matches("A123.csv"))
    #expect(!pattern.matches("a123.CSV"))
  }

  @Test func refusesInvalidMatchesAndCleansUp() async throws {
    let selector = try #require(OutputSelector(port: "data", glob: "*.csv"))
    let literal = try #require(OutputSelector(port: "one.csv", glob: nil))
    let guest = try executor { request in
      let one = request.output.appendingPathComponent("one.csv")
      switch request.step {
      case "symlink":
        try FileManager.default.createSymbolicLink(at: one, withDestinationURL: request.input)
      case "directory":
        try FileManager.default.createSymbolicLink(
          at: request.output.appendingPathComponent("results"), withDestinationURL: request.input)
      case "overlap": try Data().write(to: one)
      default: break
      }
    }
    let nested = try #require(OutputSelector(port: "data", glob: "results/*.csv"))
    let cases: [(String, VirtioFSError)] = [
      ("empty", .matchCount("data", 0)),
      ("symlink", .unsafeOutput("data")),
      ("directory", .unsafeOutput("data")),
    ]
    for (step, error) in cases {
      let output = step == "directory" ? nested : selector
      await #expect(throws: error) {
        try await guest.execute(
          runID: UUID(), step: step, microVM: .build("recipe"), inputs: [:],
          outputs: ["data": output])
      }
    }
    do {
      _ = try await guest.execute(
        runID: UUID(), step: "overlap", microVM: .build("recipe"), inputs: [:],
        outputs: ["data": selector, "one.csv": literal])
      Issue.record("Expected overlapping outputs to fail")
    } catch VirtioFSError.overlappingOutput {}
    try checkCleanup()
  }

  @Test func checksInputBeforeLaunch() async throws {
    let guest = try executor { _ in Issue.record("Unexpected launch") }
    let file = root.appendingPathComponent("input")
    try Data("wrong".utf8).write(to: file)
    let input = WorkflowInput(
      url: file, handle: ArtifactHandle(id: ArtifactID(), blob: blob), relativePath: "data")
    await #expect(throws: VirtioFSError.inputMismatch("data")) {
      try await guest.execute(
        runID: UUID(), step: "run", microVM: .build("recipe"), inputs: ["data": ["data": input]],
        outputs: [:])
    }
    await #expect(throws: VirtioFSError.unsafeInput("../data")) {
      try await guest.execute(
        runID: UUID(), step: "run", microVM: .build("recipe"), inputs: ["../data": ["data": input]],
        outputs: [:])
    }
    try FileManager.default.removeItem(at: file)
    try checkCleanup()
  }

  @Test func rejectsOverlappingInputPaths() async throws {
    let guest = try executor { _ in Issue.record("Unexpected launch") }
    let file = root.appendingPathComponent("input")
    let bytes = Data("value".utf8)
    try bytes.write(to: file)
    let blob = ArtifactBlob(
      location: artifactLocation,
      digest: digest(Data(SHA256.hash(data: bytes)), algorithm: "sha256"),
      byteCount: UInt64(bytes.count))
    let input = WorkflowInput(
      url: file, handle: ArtifactHandle(id: ArtifactID(), blob: blob), relativePath: "files/a.csv")
    do {
      _ = try await guest.execute(
        runID: UUID(), step: "run", microVM: .build("recipe"),
        inputs: ["left": ["a.csv": input], "right": ["a.csv": input]], outputs: [:])
      Issue.record("Expected overlapping inputs to fail")
    } catch VirtioFSError.unsafeInput {}
    try FileManager.default.removeItem(at: file)
    try checkCleanup()
  }

  @Test func concurrentRunsKeepIndependentFilesUntilRelease() async throws {
    let guest = try executor { request in
      try await Task.sleep(for: .milliseconds(5))
      try Data("result".utf8).write(to: request.output.appendingPathComponent("result"))
    }
    let port = try #require(OutputSelector(port: "result", glob: nil))
    let first = UUID()
    let second = UUID()
    async let one = guest.execute(
      runID: first, step: "run", microVM: .build("recipe"), inputs: [:], outputs: ["result": port])
    async let two = guest.execute(
      runID: second, step: "run", microVM: .build("recipe"), inputs: [:], outputs: ["result": port])
    let results = try await [one, two]
    #expect(
      results.allSatisfy {
        $0["result"]?["result"]?.sha256 == Data(SHA256.hash(data: Data("result".utf8)))
      })
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 2)
    try await guest.release(runID: first, step: "run")
    let endpoint = WorkflowDefinition.Endpoint(node: "run", port: "result")
    let grant = UploadGrant.reused(.init(artifactID: UUID(), reused: true))
    await #expect(throws: VirtioFSError.missingOutput) {
      try await guest.transfer(grant, runID: first, for: endpoint, filename: "result")
    }
    try await guest.transfer(grant, runID: second, for: endpoint, filename: "result")
    try await guest.release(runID: second, step: "run")
    try checkCleanup()
  }

  @Test func cancellationRemovesWorkspace() async throws {
    let guest = try executor { _ in throw CancellationError() }
    await #expect(throws: CancellationError.self) {
      try await guest.execute(
        runID: UUID(), step: "run", microVM: .build("recipe"), inputs: [:], outputs: [:])
    }
    try checkCleanup()
  }
}
