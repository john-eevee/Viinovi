import Foundation

/// Metadata for the exact revision requested. Composite multipart digests and ETags
/// must not be represented as whole-object checksums.
package struct ArtifactStorageMetadata: Sendable {
  /// The location for which metadata was returned; must equal the requested pinned location.
  let location: ArtifactLocation
  /// A comparable whole-object checksum for that revision, or `nil` when none is available.
  ///
  /// Connectors normalize algorithm identifiers and encodings to raw digest bytes.
  package let checksum: ArtifactDigest?

  package init(location: ArtifactLocation, checksum: ArtifactDigest?) {
    self.location = location
    self.checksum = checksum
  }
}

/// Receipt for bytes written to a staging destination. The connector must calculate
/// these digests from the bytes it actually writes, not echo HEAD metadata.
package struct ArtifactDownload: Sendable {
  /// The location of the object whose bytes were written.
  let location: ArtifactLocation
  /// The digest computed over the written bytes using the requested digest algorithm.
  package let digest: ArtifactDigest
  /// The exact number of bytes written to the destination.
  package let byteCount: UInt64
  /// A whole-object checksum computed while streaming when one was requested, otherwise `nil`.
  let storageChecksum: ArtifactDigest?

  package init(
    location: ArtifactLocation, digest: ArtifactDigest, byteCount: UInt64,
    storageChecksum: ArtifactDigest?
  ) {
    self.location = location
    self.digest = digest
    self.byteCount = byteCount
    self.storageChecksum = storageChecksum
  }
}

/// Read boundary for immutable objects. Uploads use a separate signed PUT and confirmation.
///
/// Implementations are the trust boundary for storage reads: they must honor the pinned
/// revision, report the requested location, and compute receipts from observed bytes rather
/// than metadata or mutable latest-object state.
package protocol ArtifactStorage: Sendable {
  /// Reads metadata without downloading the blob. A missing comparable checksum is nil.
  ///
  /// - Parameter location: The pinned location whose metadata should be read.
  /// - Returns: The reported location and an optional comparable whole-object checksum for
  ///   that exact revision.
  /// - Throws: Connector errors when the revision is missing, metadata is malformed or the
  ///   provider cannot be reached.
  func metadata(for location: ArtifactLocation) async throws -> ArtifactStorageMetadata

  /// Streams the pinned object to a new destination, returning observed byte identity.
  /// Implementations must honor cancellation, bound memory, and close/flush before returning.
  /// If checksumAlgorithm is present, compute that whole-object checksum as well.
  ///
  /// The destination is a new file inside a private staging directory. Implementations must
  /// not follow a mutable location or modify the destination after returning.
  ///
  /// - Parameters:
  ///   - location: The pinned object revision to download.
  ///   - destination: The file URL to create and write the artifact bytes to.
  ///   - digestAlgorithm: The algorithm used to compute the returned exact byte digest.
  ///   - checksumAlgorithm: An optional algorithm for an additional whole-object checksum.
  /// - Returns: The observed location, byte digest, byte count and optional storage checksum.
  /// - Throws: Connector errors, unsupported digest algorithms, I/O failures or
  ///   `CancellationError`.
  func download(
    _ location: ArtifactLocation,
    to destination: URL,
    digestAlgorithm: String,
    checksumAlgorithm: String?
  ) async throws -> ArtifactDownload
}

/// Owns a private staging directory. The consumer must discard it when finished.
package struct StagedArtifact: Sendable {
  /// The file containing the downloaded payload.
  package let fileURL: URL
  /// The private staging directory that owns `fileURL` and must be removed as a whole.
  let directory: URL

  /// Removes the staging directory and everything it contains.
  ///
  /// - Throws: The file-system error if the directory cannot be removed.
  package func discard() throws {
    try FileManager.default.removeItem(at: directory)
  }
}
