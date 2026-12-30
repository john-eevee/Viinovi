import Foundation

/// A literal port name or a relative glob with wildcards in the last component only.
struct OutputSelector: Sendable {
  private let directories: [String]
  private let filename: String
  private let wildcard: Bool

  static func isSafeName(_ name: String) -> Bool {
    !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(47)
      && !name.utf8.contains(0)
  }

  static func isSafePath(_ path: String) -> Bool {
    path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
      isSafeName(String($0))
    }
  }

  func relativePath(for name: String) -> String {
    (directories + [name]).joined(separator: "/")
  }

  init?(port: String, glob: String?) {
    guard let glob else {
      guard Self.isSafeName(port) else { return nil }
      directories = []
      filename = port
      wildcard = false
      return
    }
    let parts = glob.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard let last = parts.last, parts.allSatisfy(Self.isSafeName), !glob.contains("**"),
      !glob.allSatisfy(\.isWhitespace),
      !parts.dropLast().contains(where: { $0.utf8.contains(42) || $0.utf8.contains(63) })
    else { return nil }
    directories = Array(parts.dropLast())
    filename = last
    wildcard = true
  }

  func matches(_ name: String) -> Bool {
    guard wildcard else { return name.utf8.elementsEqual(filename.utf8) }
    let pattern = Array(filename.unicodeScalars)
    let text = Array(name.unicodeScalars)
    var index = 0
    var cursor = 0
    var star: Int?
    var consumed = 0
    while cursor < text.count {
      if index < pattern.count, pattern[index] == "*" {
        star = index
        consumed = cursor
        index += 1
      } else if index < pattern.count, pattern[index] == "?" || pattern[index] == text[cursor] {
        cursor += 1
        index += 1
      } else if let star {
        consumed += 1
        cursor = consumed
        index = star + 1
      } else {
        return false
      }
    }
    return pattern[index...].allSatisfy { $0 == "*" }
  }

  // The launcher has stopped all writers before collection. Inspect each component
  // without following links, including the directories leading to the final file.
  func resolve(in root: URL, port: String) throws -> [String: URL] {
    let manager = FileManager.default
    var directory = root
    for component in directories {
      directory.appendPathComponent(component, isDirectory: true)
      let attributes = try manager.attributesOfItem(atPath: directory.path)
      guard attributes[.type] as? FileAttributeType == .typeDirectory else {
        throw VirtioFSError.unsafeOutput(port)
      }
    }
    let names = try manager.contentsOfDirectory(atPath: directory.path).filter(matches)
    guard !names.isEmpty else { throw VirtioFSError.matchCount(port, 0) }
    var files: [String: URL] = [:]
    for name in names {
      let file = directory.appendingPathComponent(name)
      let attributes = try manager.attributesOfItem(atPath: file.path)
      guard attributes[.type] as? FileAttributeType == .typeRegular,
        attributes[.referenceCount] as? NSNumber == 1, files[name] == nil
      else { throw VirtioFSError.unsafeOutput(port) }
      files[name] = file
    }
    return files
  }
}
