import Foundation
import ViinoviCore

package struct RunnerConfiguration: Decodable, Sendable {
  struct Image: Decodable, Sendable {
    let disk: String?
    let kernel: String?
    let initramfs: String?

    func resolve() throws -> BootImage {
      switch (disk, kernel, initramfs) {
      case (let disk?, nil, nil):
        return .rawDisk(try checkedPath(disk))
      case (nil, let kernel?, let archive?):
        return .initramfs(kernel: try checkedPath(kernel), archive: try checkedPath(archive))
      default: throw APIError.invalid
      }
    }
  }

  let qemu: String
  let virtiofsd: String
  let workspace: String
  let timeoutSeconds: Int
  let images: [String: Image]
  let builds: [String: Image]

  package func executor(transfer: any WorkflowFileTransfer) throws -> any WorkflowStepExecutor {
    #if os(Linux) && arch(x86_64)
      let root = try checkedPath(workspace, directory: true)
      let launcher = QEMUVirtioFSLauncher(
        qemu: try checkedPath(qemu, executable: true),
        virtiofsd: try checkedPath(virtiofsd, executable: true), timeout: .seconds(timeoutSeconds))
      return VirtioFSExecutor(root: root, resolver: self, launcher: launcher, transfer: transfer)
    #else
      throw APIError.unavailable
    #endif
  }

  package func check(_ source: WorkflowDefinition.MicroVM) throws {
    _ = try resolve(source)
  }
}

extension RunnerConfiguration: VMImageResolver {
  func resolve(_ source: WorkflowDefinition.MicroVM) throws -> BootImage {
    let image: Image?
    switch source {
    case .image(let name): image = images[name]
    case .build(let name): image = builds[name]
    }
    guard let image else { throw APIError.invalid }
    return try image.resolve()
  }
}

private func checkedPath(
  _ path: String, directory: Bool = false, executable: Bool = false
) throws -> URL {
  let manager = FileManager.default
  var isDirectory: ObjCBool = false
  guard path.hasPrefix("/"), !path.contains(","), !path.utf8.contains(0),
    manager.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue == directory,
    executable ? manager.isExecutableFile(atPath: path) : manager.isReadableFile(atPath: path),
    !directory || manager.isWritableFile(atPath: path)
  else { throw APIError.invalid }
  return URL(fileURLWithPath: path, isDirectory: directory)
}
