import Foundation

/// Metadata for the exact revision requested. Composite multipart digests and ETags
/// must not be represented as whole-object checksums.
struct ArtifactStorageMetadata: Sendable {
  let location: ArtifactLocation
  let checksum: ArtifactDigest?
}

/// Receipt for bytes written to a staging destination. The connector must calculate
/// these digests from the bytes it actually writes, not echo HEAD metadata.
struct ArtifactDownload: Sendable {
  let location: ArtifactLocation
  let digest: ArtifactDigest
  let byteCount: UInt64
  let storageChecksum: ArtifactDigest?
}

/// Read boundary for immutable objects. Uploads use a separate signed PUT and confirmation.
protocol ArtifactStorage: Sendable {
  /// Reads metadata without downloading the blob. A missing comparable checksum is nil.
  func metadata(for location: ArtifactLocation) async throws -> ArtifactStorageMetadata

  /// Streams the pinned object to a new destination, returning observed byte identity.
  /// Implementations must honor cancellation, bound memory, and close/flush before returning.
  /// If checksumAlgorithm is present, compute that whole-object checksum as well.
  func download(
    _ location: ArtifactLocation,
    to destination: URL,
    digestAlgorithm: String,
    checksumAlgorithm: String?
  ) async throws -> ArtifactDownload
}

/// Owns a private staging directory. The consumer must discard it when finished.
struct StagedArtifact: Sendable {
  let fileURL: URL
  let directory: URL

  func discard() throws {
    try FileManager.default.removeItem(at: directory)
  }
}
