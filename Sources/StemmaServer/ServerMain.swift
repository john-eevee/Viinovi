import Foundation
import Stemma

@main
struct ServerMain {
  static func main() async {
    do {
      try await serve(environment: ProcessInfo.processInfo.environment)
    } catch {
      FileHandle.standardError.write(Data("stemma: \(error)\n".utf8))
      exit(EXIT_FAILURE)
    }
  }
}
