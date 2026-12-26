import Foundation
import NIOPosix

/// The stored reference is intentionally small, even for large artifacts.
/// Its SHA-256 protects the file, while the Rust engine computes the BLAKE3 root.
struct StructuralFingerprintFile: Codable, Sendable {
  let profile: FingerprintProfile
  let artifactDigest: ArtifactDigest
  let rootDigest: Data
}

protocol FingerprintPublisher: Sendable {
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

struct StructuralFingerprintWorker: FingerprintWorker, FingerprintGenerator {
  let pool: NIOThreadPool
  let publisher: any FingerprintPublisher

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
