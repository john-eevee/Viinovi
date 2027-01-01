import Foundation

/// A literal port name or a relative glob with wildcards in the last component only.
package struct OutputSelector: Sendable {
  package let directories: [String]
  private let filename: String
  private let wildcard: Bool

  package static func isSafeName(_ name: String) -> Bool {
    !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(47)
      && !name.utf8.contains(0)
  }

  package static func isSafePath(_ path: String) -> Bool {
    path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
      isSafeName(String($0))
    }
  }

  package func relativePath(for name: String) -> String {
    (directories + [name]).joined(separator: "/")
  }

  package init?(port: String, glob: String?) {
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

  package func matches(_ name: String) -> Bool {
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

}
