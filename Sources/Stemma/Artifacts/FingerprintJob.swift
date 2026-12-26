import Foundation

struct FingerprintJobID: Codable, Hashable, Sendable {
  let rawValue: UUID

  init(_ rawValue: UUID = UUID()) {
    self.rawValue = rawValue
  }
}

/// A worker's comparison of an artifact with its preserved fingerprint file.
/// Operational errors are thrown; incompatible representations are inconclusive.
enum FingerprintComparison: Codable, Equatable, Sendable {
  case matched
  case mismatched(detail: String)
  case inconclusive(reason: String)
}

/// Both inputs have been checked against their exact byte identities.

protocol FingerprintWorker: Sendable {
  func compare(
    artifact: URL,
    against reference: URL,
    expected: FingerprintReference
  ) async throws -> FingerprintComparison
}

/// Generation consumes a checked file and publishes a separate immutable reference.
protocol FingerprintGenerator: Sendable {
  func generate(
    artifact: URL, digest: ArtifactDigest, profile: FingerprintProfile, job: FingerprintJobID
  ) async throws -> FingerprintReference
}

enum FingerprintOperation: Codable, Equatable, Sendable {
  case generate(FingerprintProfile)
  case verify(FingerprintReference)
}

enum FingerprintJobStatus: Codable, Equatable, Sendable {
  case queued
  case running
  case generated(FingerprintReference)
  case matched
  case mismatched(detail: String)
  case inconclusive(reason: String)
  case failed(reason: String)
  case cancelled
  case superseded

  var isMismatch: Bool {
    if case .mismatched = self { return true }
    return false
  }

  var isActive: Bool {
    switch self {
    case .queued, .running: true
    default: false
    }
  }
}

/// Durable job envelope. A job snapshots the input and its profile or saved reference.
struct FingerprintJob: Codable, Equatable, Sendable {
  let id: FingerprintJobID
  let artifact: ArtifactHandle
  let operation: FingerprintOperation
  let storageChecksum: ArtifactDigest?
  let createdAt: Date
  var status: FingerprintJobStatus = .queued
  var finishedAt: Date?
}

/// Submit a committed fingerprint request. A transport must deduplicate by job ID
/// and tolerate replay after an ambiguous failure. Acceptance is independent of execution.
protocol FingerprintDispatcher: Sendable {
  func submit(_ job: FingerprintJob) async throws
  /// Stop a live execution after the repository has revoked its claim.
  func cancel(_ id: FingerprintJobID) async
}

extension FingerprintDispatcher {
  /// Recover the handoff after a process exit or failed submission. Claims protect
  /// against a delivery racing this read. The dispatcher controls when to retry.
  func replayQueued(from repository: any ArtifactRepository) async throws {
    for job in try await repository.queuedRequests() {
      try await submit(job)
    }
  }
}
