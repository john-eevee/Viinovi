import HummingbirdTesting
import Testing

@testable import ViinoviServer

@Test func healthReturnsPlainText() async throws {
  let app = try await makeApplication(environment: [:])
  try await app.test(.router) { client in
    try await client.execute(uri: "/health", method: .get) { response in
      #expect(response.status == .ok)
      #expect(String(buffer: response.body) == "ok")
    }
  }
}

@Test func unknownRouteReturnsNotFound() async throws {
  let app = try await makeApplication(environment: [:])
  try await app.test(.router) { client in
    try await client.execute(uri: "/unknown", method: .get) { response in
      #expect(response.status == .notFound)
    }
  }
}

@Test func bindsToLoopbackByDefault() async throws {
  let app = try await makeApplication(environment: [:])
  #expect(app.configuration.address == .hostname("127.0.0.1", port: 8080))
}

@Test(arguments: [1, 9000, 65535])
func acceptsValidPorts(port: Int) async throws {
  let app = try await makeApplication(environment: ["VIINOVI_PORT": String(port)])
  #expect(app.configuration.address == .hostname("127.0.0.1", port: port))
}

@Test(arguments: ["", "abc", "-1", "0", "65536"])
func rejectsInvalidPorts(value: String) async {
  await #expect(throws: ServerError.invalidPort) {
    try await makeApplication(environment: ["VIINOVI_PORT": value])
  }
}
