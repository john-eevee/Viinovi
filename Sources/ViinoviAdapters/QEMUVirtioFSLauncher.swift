#if os(Linux) && arch(x86_64)
  import Foundation
  import Glibc

  struct QEMUVirtioFSLauncher: VirtioFSLauncher {
    let qemu: URL
    let virtiofsd: URL
    let timeout: Duration

    func run(_ request: VMRequest) async throws {
      guard !request.step.isEmpty, request.step.utf8.count < 4096,
        !request.step.utf8.contains(0), !request.step.utf8.contains(10)
      else { throw VirtioFSError.invalidStep }
      let deadline = ContinuousClock.now + timeout
      let channel = try ControlChannel(directory: request.workspace)
      let input = try launch(
        virtiofsd, ["--shared-dir", request.input.path, "--socket-path", "in.sock", "--readonly"],
        in: request.workspace)
      defer { stop(input) }
      let output = try launch(
        virtiofsd, ["--shared-dir", request.output.path, "--socket-path", "out.sock"],
        in: request.workspace)
      defer { stop(output) }
      while !socketsReady(request.workspace) {
        guard input.isRunning, output.isRunning else {
          throw VirtioFSError.launchFailed("virtiofsd")
        }
        try await wait(until: deadline)
      }
      let guest = try launch(qemu, try arguments(for: request.image), in: request.workspace)
      defer { stop(guest) }
      try channel.send(request.step)
      while guest.isRunning {
        try await wait(until: deadline)
      }
      guard guest.terminationReason == .exit, guest.terminationStatus == 0 else {
        throw VirtioFSError.launchFailed("QEMU")
      }
      try channel.checkStatus()
    }

    private func socketsReady(_ directory: URL) -> Bool {
      ["in.sock", "out.sock"].allSatisfy {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
      }
    }

    private func wait(until deadline: ContinuousClock.Instant) async throws {
      guard ContinuousClock.now < deadline else { throw VirtioFSError.timeout }
      try await Task.sleep(for: .milliseconds(20))
    }

    private func launch(_ executable: URL, _ args: [String], in directory: URL) throws -> Process {
      try Task.checkCancellation()
      let process = Process()
      process.executableURL = executable
      process.arguments = args
      process.currentDirectoryURL = directory
      process.standardInput = FileHandle.nullDevice
      process.standardOutput = FileHandle.standardError
      try process.run()
      return process
    }

    private func stop(_ process: Process) {
      if process.isRunning { kill(process.processIdentifier, SIGKILL) }
      process.waitUntilExit()
    }

    private func arguments(for image: BootImage) throws -> [String] {
      var args = [
        "-machine", "q35,accel=kvm,memory-backend=mem", "-cpu", "host", "-m", "512M",
        "-object", "memory-backend-memfd,id=mem,size=512M,share=on",
        "-nodefaults", "-no-reboot", "-display", "none", "-serial", "stdio",
        "-device", "virtio-serial-pci", "-chardev", "pipe,id=control,path=control",
        "-device", "virtserialport,chardev=control,name=org.viinovi.control,nr=1",
      ]
      for name in ["in", "out"] {
        args += [
          "-chardev", "socket,id=\(name),path=\(name).sock",
          "-device", "vhost-user-fs-pci,chardev=\(name),tag=viinovi-\(name)",
        ]
      }
      switch image {
      case .rawDisk(let disk):
        guard disk.path.hasPrefix("/"), !disk.path.contains(",") else {
          throw VirtioFSError.invalidImage
        }
        args += ["-drive", "file=\(disk.path),format=raw,if=virtio,snapshot=on"]
      case .initramfs(let kernel, let archive):
        args += ["-kernel", kernel.path, "-initrd", archive.path, "-append", "console=ttyS0 quiet"]
      }
      return args
    }
  }

  // QEMU's pipe backend uses a pair of FIFOs. Keep both ends open until the VM exits
  // so a guest that never opens its serial port cannot block the host.
  private final class ControlChannel {
    private let input: Int32
    private let output: Int32

    init(directory: URL) throws {
      let request = directory.appendingPathComponent("control.in").path
      let status = directory.appendingPathComponent("control.out").path
      guard mkfifo(request, 0o600) == 0, mkfifo(status, 0o600) == 0 else {
        throw VirtioFSError.launchFailed("control channel")
      }
      input = open(request, O_RDWR | O_NONBLOCK | O_CLOEXEC)
      guard input >= 0 else { throw VirtioFSError.launchFailed("control input") }
      output = open(status, O_RDWR | O_NONBLOCK | O_CLOEXEC)
      guard output >= 0 else {
        close(input)
        throw VirtioFSError.launchFailed("control output")
      }
    }

    deinit {
      close(input)
      close(output)
    }

    func send(_ step: String) throws {
      let message = Array((step + "\n").utf8)
      guard write(input, message, message.count) == message.count else {
        throw VirtioFSError.launchFailed("step request")
      }
    }

    func checkStatus() throws {
      var bytes = [UInt8](repeating: 0, count: 5)
      let count = read(output, &bytes, bytes.count)
      guard (2...4).contains(count), bytes[count - 1] == 10,
        let line = String(bytes: bytes.prefix(count - 1), encoding: .utf8),
        let status = Int(line),
        (0...255).contains(status)
      else { throw VirtioFSError.invalidStatus }
      guard status == 0 else { throw VirtioFSError.guestFailed(status) }
    }
  }
#endif
