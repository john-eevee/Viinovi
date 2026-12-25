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

/// The engine-facing boundary. Both files are staged and integrity-checked before
/// this method is invoked. Workers must not mutate files or catalog state.
protocol FingerprintWorker: Sendable {
  func compare(
    artifact: URL,
    against reference: URL,
    profile: FingerprintProfile
  ) async throws -> FingerprintComparison
}

enum FingerprintJobStatus: Codable, Equatable, Sendable {
  case queued
  case running
  case matched
  case mismatched(detail: String)
  case inconclusive(reason: String)
  case failed(reason: String)
  case cancelled
  case superseded

  var isActive: Bool {
    switch self {
    case .queued, .running: true
    default: false
    }
  }
}

/// Durable job envelope. A job snapshots both input and reference identity.
struct FingerprintJob: Codable, Equatable, Sendable {
  let id: FingerprintJobID
  let artifact: ArtifactHandle
  let reference: FingerprintReference
  let storageChecksum: ArtifactDigest?
  let createdAt: Date
  var status: FingerprintJobStatus = .queued
  var finishedAt: Date?
}

/// Submit a committed verification request. A transport must deduplicate by job ID
/// and tolerate replay after an ambiguous failure. Acceptance is independent of execution.
protocol FingerprintDispatcher: Sendable {
  func submit(_ job: FingerprintJob) async throws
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
