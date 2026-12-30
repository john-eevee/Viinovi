import Foundation
import NIOPosix

/// The stored reference is intentionally small, even for large artifacts.
/// Its SHA-256 protects the file, while the Rust engine computes the BLAKE3 root.
///
/// This is the JSON payload published as a fingerprint reference blob. Verification decodes the
/// file and checks it against the saved reference metadata before fingerprinting the artifact
/// again.
struct StructuralFingerprintFile: Codable, Sendable {
  /// The format, comparison mode and schema version used to compute `rootDigest`.
  let profile: FingerprintProfile
  /// The exact byte digest of the artifact this reference describes.
  let artifactDigest: ArtifactDigest
  /// The 32-byte BLAKE3 structural fingerprint root produced by the Rust engine.
  let rootDigest: Data
}

/// Publishes an encoded fingerprint reference as an immutable blob.
///
/// The worker separates computation from storage so publishing can be backed by the artifact
/// catalog's storage connector. Implementations must store `bytes` unchanged and namespace the
/// object by the supplied job identifier.
protocol FingerprintPublisher: Sendable {
  /// Publishes the encoded fingerprint file for a job.
  ///
  /// - Parameters:
  ///   - bytes: The JSON-encoded `StructuralFingerprintFile` to store.
  ///   - job: The job identifier used to namespace the published object.
  /// - Returns: The pinned location, digest and byte count of the published blob.
  /// - Throws: Storage or configuration errors from the publisher.
  func publishFingerprint(_ bytes: Data, job: FingerprintJobID) async throws -> ArtifactBlob
}

extension FingerprintProfile {
  /// Names and modes follow the Rust specification. CRAM inputs that require
  /// an external reference FASTA fail as an input error in this profile.
  private static let formats: [String: Fingerprinter.Format] = [
    "fasta": .fasta, "json": .json, "fastq": .fastq, "csv": .csv, "tsv": .tsv,
    "json-lines": .jsonLines, "toml": .toml, "bed": .bed, "gff3": .gff3, "gtf": .gtf,
    "vcf": .vcf, "bcf": .bcf, "npy": .npy, "npz": .npz, "yaml": .yaml, "xml": .xml,
    "graphml": .graphML, "newick": .newick, "matrix-market": .matrixMarket, "sqlite": .sqlite,
    "tar": .tar, "zip": .zip, "arrow": .arrow, "parquet": .parquet, "hdf5": .hdf5,
    "netcdf": .netCDF, "sam": .sam, "bam": .bam, "cram": .cram, "genbank": .genBank, "embl": .embl,
  ]

  /// The engine format and comparison mode for this profile, or `nil` when unsupported.
  ///
  /// A profile is supported only when `schemaVersion` is `1`, `format` names a known engine
  /// format, and `algorithm` is a recognized mode for that format:
  /// - `structural` applies to every supported format.
  /// - `order-independent` applies to `fasta` and `fastq`.
  /// - `sequence-multiset` applies to `fasta` only.
  /// - `read-multiset` applies to `fastq` only.
  ///
  /// - Returns: The engine format and mode derived from this profile, or `nil` when the schema
  ///   version, format or algorithm combination is unsupported.
  var specification: (format: Fingerprinter.Format, mode: Fingerprinter.Mode)? {
    guard schemaVersion == 1, let formatID = Self.formats[format] else { return nil }
    switch algorithm {
    case "structural": return (formatID, .structural)
    case "order-independent" where format == "fasta" || format == "fastq":
      return (formatID, .orderIndependent)
    case "sequence-multiset" where format == "fasta": return (formatID, .sequenceMultiset)
    case "read-multiset" where format == "fastq": return (formatID, .readMultiset)
    default: return nil
    }
  }
}

/// Fingerprint worker backed by the native Rust structural fingerprint engine.
///
/// The worker computes BLAKE3 structural roots on a thread pool and stores only a compact JSON
/// reference (`StructuralFingerprintFile`) bound to the artifact's byte digest. Verification
/// recomputes the root from the staged artifact and compares it with the saved reference,
/// reporting incompatible references as inconclusive rather than as mismatches.
struct StructuralFingerprintWorker: FingerprintWorker, FingerprintGenerator {
  /// Thread pool used to run blocking native fingerprint computation and reference file reads.
  let pool: NIOThreadPool
  /// Publisher that stores encoded fingerprint reference files as immutable blobs.
  let publisher: any FingerprintPublisher

  /// Computes the artifact's structural root and publishes a bound reference file.
  ///
  /// The reference binds the profile and exact artifact digest to the computed root, then
  /// encodes the file as JSON with sorted keys before publishing it through `publisher`.
  ///
  /// - Parameters:
  ///   - artifact: The local file containing the artifact's verified bytes.
  ///   - digest: The exact byte digest of the artifact, bound into the reference.
  ///   - profile: The format, comparison mode and schema version to use.
  ///   - job: The job identifier used to namespace the published reference.
  /// - Returns: A reference whose digest, blob and profile describe the published file.
  /// - Throws: `ArtifactCatalogError.unsupportedProfile`, `Fingerprinter.Failure` from the
  ///   native engine, encoding or publisher errors, thread-pool errors, or `CancellationError`.
  func generate(
    artifact: URL, digest: ArtifactDigest, profile: FingerprintProfile, job: FingerprintJobID
  ) async throws -> FingerprintReference {
    let root = try await fingerprint(artifact, profile: profile)
    let file = StructuralFingerprintFile(profile: profile, artifactDigest: digest, rootDigest: root)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let bytes = try encoder.encode(file)
    try Task.checkCancellation()
    let blob = try await publisher.publishFingerprint(bytes, job: job)
    return FingerprintReference(artifactDigest: digest, blob: blob, profile: profile)
  }

  /// Recomputes the artifact's structural root and compares it with a saved reference.
  ///
  /// An unsupported profile or a profile that differs from the saved reference is reported as
  /// `.inconclusive` because the representations cannot be compared. A reference blob larger than
  /// 4096 bytes, an artifact digest that contradicts the saved metadata, or a root that is not 32
  /// bytes throws `ArtifactCatalogError.invalidReference`. A compatible mismatch returns
  /// `.mismatched` with both roots encoded in base64 for diagnostics.
  ///
  /// - Parameters:
  ///   - artifact: The local file containing the artifact's verified bytes.
  ///   - reference: The local file containing the preserved fingerprint reference bytes.
  ///   - expected: The reference metadata describing the file at `reference`.
  /// - Returns: `.matched`, `.mismatched(detail:)` or `.inconclusive(reason:)`.
  /// - Throws: `ArtifactCatalogError.invalidReference` when the reference metadata contradicts
  ///   the decoded file, decoding or I/O errors while reading the reference,
  ///   `Fingerprinter.Failure`, thread-pool errors, or `CancellationError` from fingerprinting.
  func compare(
    artifact: URL, against reference: URL, expected: FingerprintReference
  ) async throws -> FingerprintComparison {
    guard expected.profile.specification != nil else {
      return .inconclusive(reason: "Unsupported fingerprint profile")
    }
    guard expected.blob.byteCount <= 4096 else { throw ArtifactCatalogError.invalidReference }
    let file = try await pool.runIfActive {
      let bytes = try Data(contentsOf: reference)
      return try JSONDecoder().decode(StructuralFingerprintFile.self, from: bytes)
    }
    guard file.profile == expected.profile else {
      return .inconclusive(reason: "Fingerprint profile differs from the saved reference")
    }
    guard file.artifactDigest == expected.artifactDigest, file.rootDigest.count == 32 else {
      throw ArtifactCatalogError.invalidReference
    }
    let actual = try await fingerprint(artifact, profile: expected.profile)
    guard actual != file.rootDigest else { return .matched }
    return .mismatched(
      detail:
        "Expected \(file.rootDigest.base64EncodedString()), got \(actual.base64EncodedString())"
    )
  }

  /// Computes the 32-byte structural root for an artifact on the thread pool.
  ///
  /// Cancellation of the calling task signals the native engine's cancellation token so a long
  /// fingerprint operation can stop early. The native engine reads the file from disk at
  /// `artifact.path`.
  ///
  /// - Parameters:
  ///   - artifact: The local file containing the artifact's verified bytes.
  ///   - profile: The format, comparison mode and schema version to use.
  /// - Returns: The 32-byte structural fingerprint root.
  /// - Throws: `ArtifactCatalogError.unsupportedProfile` when no engine specification matches,
  ///   `Fingerprinter.Failure` for invalid arguments, invalid input, I/O or internal engine
  ///   errors, thread-pool errors, or `CancellationError`.
  private func fingerprint(_ artifact: URL, profile: FingerprintProfile) async throws -> Data {
    guard let spec = profile.specification else { throw ArtifactCatalogError.unsupportedProfile }
    let token = try Fingerprinter.CancellationToken()
    return try await withTaskCancellationHandler {
      try await pool.runIfActive {
        let engine = Fingerprinter(format: spec.format, mode: spec.mode, cancellation: token)
        return try engine.digest(.path(artifact.path))
      }
    } onCancel: {
      token.cancel()
    }
  }
}
