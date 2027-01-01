import Foundation
import ViinoviCore
import ViinoviWorkflow

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

if CommandLine.arguments.dropFirst().first == "validate" {
  guard CommandLine.arguments.count == 3 else {
    print("Usage: viinovi-cli validate <workflow.pkl>")
    exit(EXIT_FAILURE)
  }
  do {
    let cache = ProcessInfo.processInfo.environment["VIINOVI_WORKFLOW_CACHE"]
    _ = try await WorkflowDefinition.load(path: CommandLine.arguments[2], cacheDir: cache)
    print("ok")
    exit(EXIT_SUCCESS)
  } catch {
    print("Workflow validation failed: \(error)")
    exit(EXIT_FAILURE)
  }
}

let port = ProcessInfo.processInfo.environment["VIINOVI_PORT"] ?? "8080"
guard let number = Int(port), (1...65535).contains(number),
  let url = URL(string: "http://127.0.0.1:\(number)/health")
else {
  print("Invalid VIINOVI_PORT")
  exit(EXIT_FAILURE)
}

do {
  let (data, response) = try await URLSession.shared.data(from: url)
  guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
    print("Health check failed")
    exit(EXIT_FAILURE)
  }
  guard let message = String(bytes: data, encoding: .utf8) else {
    print("Invalid health response")
    exit(EXIT_FAILURE)
  }
  print(message)
} catch {
  print("Health check failed: \(error)")
  exit(EXIT_FAILURE)
}
