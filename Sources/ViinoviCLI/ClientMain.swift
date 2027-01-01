import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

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
