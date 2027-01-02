import Logging
import ServiceLifecycle
import ViinoviCore

/// Service lifecycle hook that periodically retries redundant storage version cleanup.
extension ArtifactUploads: Service {
  /// Runs periodic redundant-version cleanup until graceful shutdown.
  ///
  /// Runs cleanup immediately, then sleeps for 60 seconds between passes. Graceful shutdown
  /// cancellation returns cleanly; other cleanup or persistence errors propagate.
  ///
  /// - Throws: Persistence or cleanup errors other than graceful cancellation.
  package func run() async throws {
    do {
      try await cancelWhenGracefulShutdown {
        while !Task.isCancelled {
          if let repository = repository as? SQLiteArtifactRepository {
            try await repository.expireAssets()
            try await repository.pruneRunEvents()
          }
          try await cleanRedundantVersions()
          try await Task.sleep(for: .seconds(60))
        }
      }
    } catch is CancellationError {
      return
    }
  }

  /// Retry after restart and independently of upload responses. A failure on
  /// one version must not block the rest of the queue.
  ///
  /// Reads the cleanup queue for this storage namespace and deletes each queued version that
  /// is still referenced by no registration. Successful deletions remove the queue entry. A
  /// failed deletion is logged and skipped; a cancellation observed while handling a failure
  /// is rethrown.
  ///
  /// - Throws: Repository errors or `CancellationError` when cancellation is observed.
  func cleanRedundantVersions() async throws {
    let versions = try await repository.redundantVersions(storage: storage.namespace)
    for location in versions {
      try Task.checkCancellation()
      do {
        try await storage.deleteRedundant(location)
      } catch {
        try Task.checkCancellation()
        Logger(label: "viinovi.uploads").warning(
          "Could not delete redundant object \(location.key)")
        continue
      }
      try await repository.finishCleanup(location)
    }
  }
}
