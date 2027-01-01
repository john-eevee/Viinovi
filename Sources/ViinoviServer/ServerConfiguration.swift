import Configuration
import Foundation
import PklSwift
import ViinoviAdapters

#if !os(Windows)
  #if canImport(Glibc)
    import Glibc
  #elseif canImport(Darwin)
    import Darwin
  #endif
#endif

/// Server settings loaded from a Pkl module and environment variables.
///
/// When `VIINOVI_CONFIG` is set, its value names a Pkl module that is evaluated and decoded
/// into this type. Otherwise the defaults are port `8080` with storage disabled. The port
/// may be overridden by `VIINOVI_PORT`, which must contain an integer from 1 to 65535.
/// Storage settings come only from Pkl; omit `storage` or set it to `null` to disable
/// S3-backed uploads.
struct ServerConfiguration: Decodable, Sendable {
  /// TCP port on which the HTTP server listens.
  ///
  /// Defaults to `8080` when neither the Pkl module nor `VIINOVI_PORT` supplies a value.
  /// ``load(environment:)`` rejects values outside `1...65535`.
  let port: Int
  /// Optional S3 storage settings decoded from the Pkl module's `storage` property.
  ///
  /// `nil` when storage is omitted or `null`, which disables direct artifact uploads and
  /// the catalog-backed upload routes.
  let storage: S3Configuration?

  /// Loads server settings from environment variables and an optional Pkl module.
  ///
  /// `VIINOVI_CONFIG` names the Pkl module to evaluate. Evaluation allows only `file:` and
  /// `pkl:` imports, allows no external resources, and times out after five seconds. If
  /// `VIINOVI_CONFIG` is unset, no module is evaluated and the resolved defaults are port
  /// `8080` with `storage` set to `nil`. The module must decode into `ServerConfiguration`,
  /// with an integer `port` and an optional `storage` object matching ``S3Configuration``.
  ///
  /// `VIINOVI_PORT`, when present, overrides the port from the Pkl module or default. The
  /// final port must be an integer in `1...65535`; storage settings are not overridden by
  /// the environment.
  ///
  /// - Parameter environment: Environment dictionary to read configuration from, such as
  ///   the process environment or a test fixture.
  /// - Returns: The resolved configuration with the validated port and the Pkl-provided
  ///   storage settings.
  /// - Throws: ``ServerError/invalidPort`` when the resolved port is not an integer from 1
  ///   to 65535, or any error raised while evaluating or decoding the Pkl module, such as a
  ///   missing file, invalid schema or evaluation timeout.
  static func load(environment: [String: String]) async throws -> Self {
    let reader = ConfigReader(
      provider: EnvironmentVariablesProvider(environmentVariables: environment))
    let defaults: Self
    if let path = reader.string(forKey: "viinovi.config") {
      configurePklExecutable()
      let options = EvaluatorOptions(
        allowedModules: ["file:", "pkl:"], allowedResources: [], timeout: .seconds(5))
      defaults = try await withEvaluator(options: options) { evaluator in
        try await evaluator.evaluateModule(source: .path(path), as: Self.self)
      }
    } else {
      defaults = Self(port: 8080, storage: nil)
    }

    let value = reader.string(forKey: "viinovi.port", default: String(defaults.port))
    guard let port = Int(value), (1...65535).contains(port) else {
      throw ServerError.invalidPort
    }
    return Self(port: port, storage: defaults.storage)
  }
}

#if !os(Windows)
  /// Exposes the located `pkl` executable to PklSwift through `PKL_EXEC`.
  ///
  /// PklSwift 0.11.0 scans `PATH` with `contentsOfDirectory` and stops when it
  /// encounters a missing directory, so a stale `PATH` entry prevents module
  /// evaluation. Resolve the executable without listing directories and only set
  /// `PKL_EXEC` when it is not already configured.
  private func configurePklExecutable() {
    guard ProcessInfo.processInfo.environment["PKL_EXEC"] == nil,
      let path = ProcessInfo.processInfo.environment["PATH"]
    else { return }
    for directory in path.split(separator: ":", omittingEmptySubsequences: false) {
      if directory.isEmpty { continue }
      let candidate = String(directory) + "/pkl"
      if candidate.contains(" ") { continue }
      if FileManager.default.isExecutableFile(atPath: candidate) {
        setenv("PKL_EXEC", candidate, 0)
        return
      }
    }
  }
#endif
