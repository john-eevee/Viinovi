/// The executor gets a snapshot of the program, independent of the workflow directory.
package enum GuestProgram: Codable, Equatable, Sendable {
  case command([String])
  case script(String, interpreter: String? = nil)
}

extension WorkflowDefinition {
  package struct Entrypoint: Codable, Equatable, Sendable {
    package let command: [String]?
    package let script: String?
    package let file: String?
    package let interpreter: String?

    init(
      command: [String]? = nil, script: String? = nil, file: String? = nil,
      interpreter: String? = nil
    ) {
      self.command = command
      self.script = script
      self.file = file
      self.interpreter = interpreter
    }

    package func validText(_ text: String) -> Bool {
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

  }
}
