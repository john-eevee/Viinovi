import Foundation
import GRDB
import Testing

@testable import Stemma

@Suite("SQLite artifact repository")
struct ArtifactCatalogPersistenceTests {
  private func temporaryDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("stemma-catalog-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
  }

  private func executeSQL(at path: String, _ sql: String) throws {
    let queue = try DatabaseQueue(path: path)
    try queue.write { try $0.execute(sql: sql) }
  }

  @Test func reopensRegistrationsJobsAndEvidence() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("catalog.sqlite").path
    let catalog = try makeCatalog(path: path)
    let id = try await catalog.register(registration(fingerprint: nil))
    try await catalog.attachFingerprint(reference, to: id)
    let alias = try await catalog.register(registration())
    let job = try await catalog.fingerprint(id)
    let before = try await catalog.inspect(id)
    let reopened = try makeCatalog(path: path)
    #expect(throws: DatabaseError.self) {
      try executeSQL(at: path, "UPDATE fingerprint_references SET reference = X'00'")
    }
    #expect(try await reopened.inspect(id) == before)
    #expect(try await reopened.repository.lookup(digest: blob.digest) == [id, alias])
    let other = digest(content, algorithm: "other")
    #expect(try await reopened.repository.lookup(digest: other).isEmpty)
    try await reopened.dispatcher.replayQueued(from: reopened.repository)
    _ = try await reopened.runSubmittedJob(
      job, using: RecordingWorker(.mismatched(detail: "different"))
    )
    let quarantined = try await reopened.inspect(id)
    let recovered = try makeCatalog(path: path)
    #expect(try await recovered.inspect(id) == quarantined)
    #expect(try await recovered.repository.job(job).status == .mismatched(detail: "different"))
    #expect(try await recovered.repository.queuedRequests().isEmpty)
    #expect(try await recovered.inspect(alias).integrity == .unverified)
  }

  @Test func recoveryFencesOldClaimAndPreservesVerifiedEvidence() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("catalog.sqlite").path
    let catalog = try makeCatalog(path: path)
    let id = try await catalog.register(registration())
    let jobID = try await catalog.verify(id)
    let job = try await catalog.repository.job(jobID)
    let old = try await catalog.repository.claim(job)
    let reopened = try makeCatalog(path: path)
    #expect(try await reopened.repository.job(jobID).status == .running)
    let interrupted = try await reopened.repository.runningClaim(for: jobID)
    try await reopened.repository.requeueInterrupted(#require(interrupted))
    let current = try await reopened.repository.claim(job)
    await #expect(throws: ArtifactCatalogError.jobSuperseded(jobID)) {
      try await catalog.repository.requeueInterrupted(old)
    }
    await #expect(throws: ArtifactCatalogError.jobSuperseded(jobID)) {
      try await catalog.repository.finish(old, status: .mismatched(detail: "late"))
    }
    _ = try await reopened.repository.finish(current, status: .matched)
    let saved = try makeCatalog(path: path)
    #expect(try await saved.inspect(id).integrity == reopened.inspect(id).integrity)
    #expect(try await saved.repository.job(jobID).status == .matched)
  }

  @Test func concurrentConnectionsShareOneReferenceRequestAndClaim() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("catalog.sqlite").path
    let dispatcher = RecordingDispatcher()
    let first = try makeCatalog(dispatcher: dispatcher, path: path)
    let second = try makeCatalog(dispatcher: dispatcher, path: path)
    let id = try await first.register(registration(fingerprint: nil))
    let alternative = FingerprintReference(
      artifactDigest: blob.digest, blob: reference.blob,
      profile: .init(format: "fasta", algorithm: "structural", schemaVersion: 2)
    )
    async let left = attach(reference, to: id, in: first)
    async let right = attach(alternative, to: id, in: second)
    let (attached, other) = try await (left, right)
    #expect(attached != other)
    let record = try await first.inspect(id)
    #expect(record.fingerprint == (attached ? reference : alternative))
    #expect(record.observations.count == 1)

    async let firstID = first.verify(id)
    async let secondID = second.verify(id)
    let (jobID, duplicate) = try await (firstID, secondID)
    #expect(jobID == duplicate)
    let submitted = await dispatcher.submissions
    #expect(submitted.count == 1)
    let job = try #require(submitted.first)
    #expect(job.reference == record.fingerprint)
    async let firstClaim = claim(job, in: first)
    async let secondClaim = claim(job, in: second)
    let (won, lost) = try await (firstClaim, secondClaim)
    #expect(won != lost)
    #expect(try await second.repository.job(jobID).status == .running)
  }

  private func attach(
    _ reference: FingerprintReference, to id: ArtifactID, in catalog: ArtifactCatalog
  ) async throws -> Bool {
    do {
      try await catalog.attachFingerprint(reference, to: id)
      return true
    } catch ArtifactCatalogError.referenceAlreadyAttached(id) {
      return false
    }
  }

  private func claim(_ job: FingerprintJob, in catalog: ArtifactCatalog) async throws -> Bool {
    do {
      _ = try await catalog.repository.claim(job)
      return true
    } catch ArtifactCatalogError.jobNotQueued(job.id) {
      return false
    }
  }

  @Test func refusesCorruptAndUnsupportedDatabases() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("catalog.sqlite")
    let corrupt = Data("not SQLite".utf8)
    try corrupt.write(to: url)
    #expect(throws: DatabaseError.self) { try makeCatalog(path: url.path) }
    #expect(try Data(contentsOf: url) == corrupt)
    let path = directory.appendingPathComponent("future.sqlite").path
    try executeSQL(at: path, "PRAGMA user_version = 42")
    #expect(throws: ArtifactCatalogError.unsupportedCatalogVersion(42)) {
      try makeCatalog(path: path)
    }
  }

  @Test func failedRequestRollsBackEvidenceBeforeDispatch() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("catalog.sqlite").path
    let dispatcher = RecordingDispatcher()
    let catalog = try makeCatalog(dispatcher: dispatcher, path: path)
    let id = try await catalog.register(registration())
    try executeSQL(
      at: path,
      """
      CREATE TRIGGER reject_request BEFORE INSERT ON verification_requests
      BEGIN SELECT RAISE(ABORT, 'injected failure'); END
      """)
    await #expect(throws: DatabaseError.self) { try await catalog.verify(id) }
    #expect(await dispatcher.submissions.isEmpty)
    #expect(try await catalog.repository.queuedRequests().isEmpty)
    #expect(try await catalog.inspect(id).observations.isEmpty)
  }

  @Test func failedVerdictRollsBackJobAndIntegrity() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("catalog.sqlite").path
    let catalog = try makeCatalog(path: path)
    let id = try await catalog.register(registration())
    let jobID = try await catalog.verify(id)
    let claim = try await catalog.repository.claim(catalog.repository.job(jobID))
    let before = try await catalog.inspect(id)
    try executeSQL(
      at: path,
      """
      CREATE TRIGGER reject_evidence BEFORE INSERT ON observations
      BEGIN SELECT RAISE(ABORT, 'injected failure'); END
      """)
    await #expect(throws: DatabaseError.self) {
      try await catalog.repository.finish(claim, status: .mismatched(detail: "different"))
    }
    #expect(try await catalog.inspect(id) == before)
    #expect(try await catalog.repository.job(jobID).status == .running)
    try executeSQL(at: path, "DROP TRIGGER reject_evidence")
    _ = try await catalog.repository.finish(claim, status: .mismatched(detail: "different"))
    #expect(try await catalog.inspect(id).integrity.isInvalidated)
  }
}
