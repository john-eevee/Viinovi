import Foundation
import Testing

@testable import ViinoviServer

private func fixture(_ name: String) -> String {
  URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("Fixtures")
    .appendingPathComponent(name).path
}

@Test func readsEvaluatedPklPort() async throws {
  let app = try await makeApplication(environment: ["VIINOVI_CONFIG": fixture("server.pkl")])
  #expect(app.configuration.address == .hostname("127.0.0.1", port: 9001))
}

@Test func readsEventRetentionAndDefaultsToSevenDays() async throws {
  let defaults = try await ServerConfiguration.load(environment: [:])
  #expect(defaults.eventRetentionSeconds == 604800)
  let settings = try await ServerConfiguration.load(environment: [
    "VIINOVI_CONFIG": fixture("server.pkl")
  ])
  #expect(settings.eventRetentionSeconds == 3600)
}

@Test func environmentOverridesPklPort() async throws {
  let app = try await makeApplication(environment: [
    "VIINOVI_CONFIG": fixture("server.pkl"),
    "VIINOVI_PORT": "9002",
  ])
  #expect(app.configuration.address == .hostname("127.0.0.1", port: 9002))
}

@Test(arguments: ["missing.pkl", "invalid.pkl", "invalid-type.pkl"])
func refusesInvalidModules(name: String) async {
  await #expect(throws: (any Error).self) {
    try await makeApplication(environment: [
      "VIINOVI_CONFIG": fixture(name), "VIINOVI_PORT": "9002",
    ])
  }
}

@Test func validatesPortWithoutSchema() async {
  await #expect(throws: ServerError.invalidPort) {
    try await makeApplication(environment: ["VIINOVI_CONFIG": fixture("invalid-port.pkl")])
  }
}
