import Foundation

import _NIOFileSystem

/// The executor gets a snapshot of the program, independent of the workflow directory.
enum GuestProgram: Equatable, Sendable {
  case command([String])
  case script(String, interpreter: String? = nil)
}

extension WorkflowDefinition {
  struct Entrypoint: Decodable, Sendable {
    let command: [String]?
    let script: String?
    let file: String?
    let interpreter: String?

    init(
      command: [String]? = nil, script: String? = nil, file: String? = nil,
      interpreter: String? = nil
    ) {
      self.command = command
      self.script = script
      self.file = file
      self.interpreter = interpreter
    }

    private func validText(_ text: String) -> Bool {
      text.contains { !$0.isWhitespace } && !text.utf8.contains(0)
    }

    var isValid: Bool {
      if let command {
        return script == nil && file == nil && interpreter == nil
          && command.first.map(validText) == true && command.allSatisfy { !$0.utf8.contains(0) }
      }
      guard interpreter.map(validText) != false else { return false }
      if let script { return file == nil && validText(script) }
      guard let file else { return false }
      return validText(file) && OutputSelector.isSafePath(file)
    }

    func resolve(in directory: URL, step: String) async throws -> GuestProgram {
      if let command { return .command(command) }
      if let script { return .script(script, interpreter: interpreter) }
      guard let file, OutputSelector.isSafePath(file) else {
        throw ValidationError.invalidEntrypoint(step)
      }
      var path = directory
      let components = file.split(separator: "/")
      for (index, component) in components.enumerated() {
        path.appendPathComponent(String(component))
        let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
        let expected: FileAttributeType =
          index == components.count - 1 ? .typeRegular : .typeDirectory
        guard attributes[.type] as? FileAttributeType == expected else {
          throw ValidationError.invalidEntrypoint(step)
        }
      }
      let bytes = try await FileSystem.shared.withFileHandle(
        forReadingAt: FilePath(path.path), options: .init(followSymbolicLinks: false)
      ) { handle in
        try await handle.readToEnd(maximumSizeAllowed: .mebibytes(1))
      }
      guard let source = String(bytes: bytes.readableBytesView, encoding: .utf8), validText(source)
      else { throw ValidationError.invalidEntrypoint(step) }
      return .script(source, interpreter: interpreter)
    }
  }
}
