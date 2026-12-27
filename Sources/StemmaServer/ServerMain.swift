import Foundation
import Stemma

/// The executable entry point for the ``stemma`` server.
///
/// Reads configuration from the process environment and runs the HTTP service
/// exposed by ``Stemma/serve(environment:)`` until it receives a shutdown
/// signal.
struct ServerMain {
  /// Runs the server and converts any failure into a non-zero process exit.
  ///
  /// Passes the current process environment to `serve(environment:)`, which
  /// reads settings such as `STEMMA_CONFIG` and `STEMMA_PORT`. Because this is
  /// the executable's top-level entry point, errors are reported to standard
  /// error as `stemma: <error>` and the process exits with status
  /// `EXIT_FAILURE` instead of propagating the error.
  static func main() async {
    do {
      try await serve(environment: ProcessInfo.processInfo.environment)
    } catch {
      FileHandle.standardError.write(Data("stemma: \(error)\n".utf8))
      exit(EXIT_FAILURE)
    }
  }
}
