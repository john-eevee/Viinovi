import Crypto
import Foundation

import _NIOFileSystem

enum VirtioFSError: Error, Equatable {
  case unsafeInput(String)
  case inputMismatch(String)
  case unsafeOutput(String)
  case matchCount(String, Int)
  case overlappingOutput(String)
  case duplicateStep
  case missingOutput
  case invalidStep
  case invalidProgram
  case invalidImage
  case launchFailed(String)
  case invalidStatus
  case guestFailed(Int)
  case timeout
}

enum BootImage: Sendable {
  case rawDisk(URL)
  case initramfs(kernel: URL, archive: URL)
}

protocol VMImageResolver: Sendable {
  func resolve(_ source: WorkflowDefinition.MicroVM) async throws -> BootImage
}

struct VMRequest: Sendable {
  let step: String
  let image: BootImage
  let workspace: URL
  let input: URL
  let output: URL
}

protocol VirtioFSLauncher: Sendable {
  /// Return only after the VM and both share daemons have stopped, including on failure.
  func run(_ request: VMRequest) async throws
}

protocol WorkflowFileTransfer: Sendable {
  func upload(_ file: URL, size: UInt64, grant: UploadGrant) async throws
}

actor VirtioFSExecutor: WorkflowStepExecutor {
  private struct Key: Hashable {
    let runID: UUID
    let step: String
  }

  private struct Workspace {
    let directory: URL
    let files: PortFiles<URL>
    let uploads: PortFiles<ArtifactUpload>
  }

  private let root: URL
  private let resolver: any VMImageResolver
  private let launcher: any VirtioFSLauncher
  private let transfer: any WorkflowFileTransfer
  private var workspaces: [Key: Workspace] = [:]
  private var running: Set<Key> = []

  init(
    root: URL, resolver: any VMImageResolver, launcher: any VirtioFSLauncher,
    transfer: any WorkflowFileTransfer
  ) {
    self.root = root
    self.resolver = resolver
    self.launcher = launcher
    self.transfer = transfer
  }

  func execute(
    _ invocation: StepInvocation, inputs: PortFiles<WorkflowInput>,
    outputs: [String: OutputSelector]
  ) async throws -> PortFiles<ArtifactUpload> {
    let key = Key(runID: invocation.runID, step: invocation.step)
    guard workspaces[key] == nil, running.insert(key).inserted else {
      throw VirtioFSError.duplicateStep
    }
    defer { running.remove(key) }
    let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let manager = FileManager.default
    try manager.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    do {
      let input = directory.appendingPathComponent("in", isDirectory: true)
      let output = directory.appendingPathComponent("out", isDirectory: true)
      try manager.createDirectory(at: input, withIntermediateDirectories: false)
      try manager.createDirectory(at: output, withIntermediateDirectories: false)
      try stage(invocation.program, in: input)
      try await stage(inputs, in: input)
      let image = try await resolver.resolve(invocation.microVM)
      try Task.checkCancellation()
      try await launcher.run(
        VMRequest(
          step: invocation.step, image: image, workspace: directory, input: input, output: output))
      try Task.checkCancellation()
      let workspace = try await collect(outputs, in: output, workspace: directory)
      try Task.checkCancellation()
      workspaces[key] = workspace
      return workspace.uploads
    } catch {
      try manager.removeItem(at: directory)
      throw error
    }
  }

  // The program lives on the read-only share. NUL framing preserves empty arguments,
  // whitespace and shell metacharacters without evaluating the command as shell text.
  private func stage(_ program: GuestProgram, in directory: URL) throws {
    let metadata = directory.appendingPathComponent(".viinovi")
    try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: false)
    let arguments: [String]
    switch program {
    case .command(let command):
      arguments = command
    case .script(let source, let interpreter):
      guard !source.utf8.contains(0) else { throw VirtioFSError.invalidProgram }
      try Data(source.utf8).write(to: metadata.appendingPathComponent("script"))
      let invocation = interpreter.map { [$0] } ?? ["/bin/sh", "-e"]
      arguments = invocation + ["/viinovi/in/.viinovi/script"]
    }
    guard let executable = arguments.first, !executable.isEmpty,
      arguments.allSatisfy({ !$0.utf8.contains(0) })
    else { throw VirtioFSError.invalidProgram }
    var bytes = Data()
    for argument in arguments {
      bytes.append(contentsOf: argument.utf8)
      bytes.append(0)
    }
    try bytes.write(to: metadata.appendingPathComponent("argv"))
  }

  private func stage(_ inputs: PortFiles<WorkflowInput>, in directory: URL) async throws {
    var paths: Set<String> = []
    for (port, members) in inputs {
      guard OutputSelector.isSafeName(port), !members.isEmpty else {
        throw VirtioFSError.unsafeInput(port)
      }
      for (name, file) in members {
        guard OutputSelector.isSafeName(name), OutputSelector.isSafePath(file.relativePath),
          file.relativePath.split(separator: "/").first != ".viinovi",
          paths.insert(file.relativePath).inserted
        else { throw VirtioFSError.unsafeInput(port) }
        let target = directory.appendingPathComponent(file.relativePath)
        try FileManager.default.createDirectory(
          at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staged = try await Self.hash(file.url, copyingTo: target)
        let blob = file.handle.blob
        guard staged.digest == blob.digest, staged.byteCount == blob.byteCount else {
          throw VirtioFSError.inputMismatch(port)
        }
      }
    }
  }

  private func collect(
    _ selectors: [String: OutputSelector], in output: URL, workspace: URL
  ) async throws -> Workspace {
    var files: PortFiles<URL> = [:]
    var selected: Set<String> = []
    for (port, selector) in selectors {
      let members = try selector.resolve(in: output, port: port)
      for file in members.values where !selected.insert(file.path).inserted {
        throw VirtioFSError.overlappingOutput(port)
      }
      files[port] = members
    }
    var uploads: PortFiles<ArtifactUpload> = [:]
    for (port, members) in files {
      for (name, file) in members {
        let upload = try await Self.hash(file)
        guard upload.isValid else { throw UploadError.invalidRequest }
        uploads[port, default: [:]][name] = upload
      }
    }
    return Workspace(directory: workspace, files: files, uploads: uploads)
  }

  private static func hash(
    _ file: URL, copyingTo target: URL? = nil
  ) async throws -> ArtifactUpload {
    try await FileSystem.shared.withFileHandle(
      forReadingAt: FilePath(file.path), options: .init(followSymbolicLinks: false)
    ) { source in
      if let target {
        return try await FileSystem.shared.withFileHandle(forWritingAt: FilePath(target.path)) {
          try await digest(source, name: file.lastPathComponent, copy: $0)
        }
      }
      return try await digest(source, name: file.lastPathComponent, copy: nil)
    }
  }

  private static func digest(
    _ source: ReadFileHandle, name: String, copy: WriteFileHandle?
  ) async throws -> ArtifactUpload {
    var hash = SHA256()
    var size: Int64 = 0
    for try await chunk in source.readChunks() {
      try Task.checkCancellation()
      if let copy {
        let written = try await copy.write(contentsOf: chunk, toAbsoluteOffset: size)
        guard written == chunk.readableBytes else { throw ArtifactCatalogError.transferMismatch }
      }
      chunk.withUnsafeReadableBytes { hash.update(bufferPointer: $0) }
      size += Int64(chunk.readableBytes)
    }
    return ArtifactUpload(
      sha256: Data(hash.finalize()), byteCount: UInt64(size), originalName: name)
  }

  func transfer(
    _ grant: UploadGrant, runID: UUID, for output: WorkflowDefinition.Endpoint, filename: String
  ) async throws {
    let key = Key(runID: runID, step: output.node)
    guard let workspace = workspaces[key], let file = workspace.files[output.port]?[filename],
      let upload = workspace.uploads[output.port]?[filename]
    else { throw VirtioFSError.missingOutput }
    try await transfer.upload(file, size: upload.byteCount, grant: grant)
  }

  func release(runID: UUID, step: String) throws {
    let key = Key(runID: runID, step: step)
    guard let workspace = workspaces[key] else { return }
    try FileManager.default.removeItem(at: workspace.directory)
    workspaces[key] = nil
  }
}
