extension FingerprintProfile {
  /// Names and modes follow the Rust specification. CRAM inputs that require
  /// an external reference FASTA fail as an input error in this profile.
  package enum Format: String {
    case fasta
    case json
    case fastq
    case csv
    case tsv
    case jsonLines = "json-lines"
    case toml
    case bed
    case gff3
    case gtf
    case vcf
    case bcf
    case npy
    case npz
    case yaml
    case xml
    case graphML = "graphml"
    case newick
    case matrixMarket = "matrix-market"
    case sqlite
    case tar
    case zip
    case arrow
    case parquet
    case hdf5
    case netCDF = "netcdf"
    case sam
    case bam
    case cram
    case genBank = "genbank"
    case embl
  }

  package enum Mode {
    case structural, orderIndependent, sequenceMultiset, readMultiset
  }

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
  package var specification: (format: Format, mode: Mode)? {
    guard schemaVersion == 1, let formatID = Format(rawValue: format) else { return nil }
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
