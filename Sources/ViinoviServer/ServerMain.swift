import Foundation

/// The executable entry point for `viinovi-server`.
///
/// Reads configuration from the process environment and runs the HTTP service
/// exposed by ``serve(environment:)`` until it receives a shutdown
/// signal.
@main
struct ServerMain {
  /// Runs the server and converts any failure into a non-zero process exit.
  ///
  /// Passes the current process environment to `serve(environment:)`, which
  /// reads settings such as `VIINOVI_CONFIG` and `VIINOVI_PORT`. Because this is
  /// the executable's entry point, errors are reported to standard
  /// error as `viinovi-server: <error>` and the process exits with status
  /// `EXIT_FAILURE` instead of propagating the error.
  static func main() async {
    do {
      try await serve(environment: ProcessInfo.processInfo.environment)
    } catch {
      FileHandle.standardError.write(Data("viinovi-server: \(error)\n".utf8))
      exit(EXIT_FAILURE)
    }
  }
}
