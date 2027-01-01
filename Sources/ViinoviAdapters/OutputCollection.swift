import Foundation
import ViinoviCore

extension OutputSelector {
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
