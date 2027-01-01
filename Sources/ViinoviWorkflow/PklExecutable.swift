import Foundation

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

/// PklSwift 0.11.0 can fail when listing a missing PATH directory.
/// Resolve the executable once before starting concurrent evaluators.
package func configurePklExecutable() {
  _ = pklExecutableConfigured
}

private let pklExecutableConfigured: Void = {
  guard ProcessInfo.processInfo.environment["PKL_EXEC"] == nil,
    let path = ProcessInfo.processInfo.environment["PATH"]
  else { return }
  for directory in path.split(separator: ":") {
    let candidate = String(directory) + "/pkl"
    // PklSwift splits PKL_EXEC on spaces.
    guard !candidate.contains(" "), FileManager.default.isExecutableFile(atPath: candidate)
    else { continue }
    setenv("PKL_EXEC", candidate, 0)
    return
  }
}()
