import Foundation
import Testing

@testable import ViinoviAdapters

private struct Manifest: Decodable {
  let rootDigest: [UInt8]

  enum CodingKeys: String, CodingKey {
    case rootDigest = "root_digest"
  }
}

@Test func jsonDigestMatchesManifestAndIgnoresObjectOrder() throws {
  let fingerprinter = Fingerprinter(format: .json)
  let input = Fingerprinter.Input.bytes(Data(#"{"a":1,"b":[2,3]}"#.utf8))
  let reordered = Fingerprinter.Input.bytes(Data(#"{"b":[2,3], "a":1}"#.utf8))
  let digest = try fingerprinter.digest(input)
  #expect(digest.count == 32)
  #expect(try fingerprinter.digest(reordered) == digest)
  let manifest = try JSONDecoder().decode(Manifest.self, from: fingerprinter.manifest(input))
  #expect(Data(manifest.rootDigest) == digest)
}

@Test func pathAndBytesAgreeWithCRAMReference() throws {
  let fixtures = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Vendored/structural-fingerprint/tests/data/formats")
  let reference = try Data(contentsOf: fixtures.appendingPathComponent("reference.fa"))
  let file = fixtures.appendingPathComponent("sample.cram")
  let fingerprinter = Fingerprinter(format: .cram, referenceFASTA: reference)
  let bytes = Fingerprinter.Input.bytes(try Data(contentsOf: file))
  let path = Fingerprinter.Input.path(file.path)
  #expect(try fingerprinter.digest(path) == fingerprinter.digest(bytes))
  #expect(try fingerprinter.manifest(path) == fingerprinter.manifest(bytes))
}

@Test func orderingModeReachesRust() throws {
  let first = Fingerprinter.Input.bytes(Data(">a\nACGT\n>b\nTT\n".utf8))
  let second = Fingerprinter.Input.bytes(Data(">b\nTT\n>a\nACGT\n".utf8))
  let ordered = Fingerprinter(format: .fasta)
  let unordered = Fingerprinter(format: .fasta, mode: .orderIndependent)
  #expect(try ordered.digest(first) != ordered.digest(second))
  #expect(try unordered.digest(first) == unordered.digest(second))
}

@Test func cancelledTokenStopsBothOperations() throws {
  let token = try Fingerprinter.CancellationToken()
  let fingerprinter = Fingerprinter(format: .json, cancellation: token)
  let input = Fingerprinter.Input.bytes(Data("{}".utf8))
  #expect(!token.isCancelled)
  token.cancel()
  #expect(token.isCancelled)
  #expect(throws: CancellationError.self) { try fingerprinter.digest(input) }
  #expect(throws: CancellationError.self) { try fingerprinter.manifest(input) }
}

@Test func invalidInputsReturnErrors() {
  let fingerprinter = Fingerprinter(format: .json)
  #expect(throws: Fingerprinter.Failure.invalidArgument("Paths cannot contain NUL bytes")) {
    try fingerprinter.digest(.path("file\0.json"))
  }
  #expect(throws: Fingerprinter.Failure.self) { try fingerprinter.manifest(.bytes(Data())) }
  #expect(throws: Fingerprinter.Failure.self) {
    try fingerprinter.digest(.path("missing-\(UUID().uuidString).json"))
  }
  let unsupported = Fingerprinter(format: .json, mode: .readMultiset)
  #expect(throws: Fingerprinter.Failure.self) { try unsupported.digest(.bytes(Data("{}".utf8))) }
}
