import Foundation
import StructuralFingerprint

/// Synchronous structural fingerprinting for an artifact in memory or on disk.
///
/// Wraps the Rust `structural-fingerprint` engine to produce a BLAKE3 structural root and a
/// JSON manifest describing the parsed artifact. Each call is blocking and independent; reuse
/// one `Fingerprinter` for a fixed format, mode, CRAM reference and cancellation token.
///
/// ```swift
/// import Foundation
/// import Viinovi
///
/// let fingerprinter = Fingerprinter(format: .json)
/// let input = Fingerprinter.Input.bytes(Data(#"{"a":1}"#.utf8))
/// let digest = try fingerprinter.digest(input)      // 32 bytes
/// let manifest = try fingerprinter.manifest(input)  // UTF-8 JSON
/// ```
public struct Fingerprinter: Sendable {
  /// The artifact source passed to `digest(_:)` or `manifest(_:)`.
  public enum Input: Sendable {
    /// Artifact content held in memory.
    case bytes(Data)
    /// Filesystem path to the artifact, interpreted by the native engine.
    ///
    /// Paths are rejected if they contain NUL bytes.
    case path(String)
  }

  /// An artifact format understood by the native structural fingerprint engine.
  ///
  /// Every format supports `.structural` mode. FASTA and FASTQ additionally support the
  /// record-collection modes described on `Mode`.
  public struct Format: Sendable {
    /// Numeric format identifier passed to the native engine.
    fileprivate let id: Int32

    /// Wraps a native format identifier.
    private init(_ id: Int) { self.id = Int32(id) }

    /// FASTA sequence records.
    public static let fasta = Format(SF_FORMAT_FASTA)
    /// JSON values.
    public static let json = Format(SF_FORMAT_JSON)
    /// FASTQ sequence and quality records.
    public static let fastq = Format(SF_FORMAT_FASTQ)
    /// Comma-separated table.
    public static let csv = Format(SF_FORMAT_CSV)
    /// Tab-separated table.
    public static let tsv = Format(SF_FORMAT_TSV)
    /// Newline-delimited JSON values.
    public static let jsonLines = Format(SF_FORMAT_JSON_LINES)
    /// TOML configuration.
    public static let toml = Format(SF_FORMAT_TOML)
    /// BED intervals.
    public static let bed = Format(SF_FORMAT_BED)
    /// GFF3 features.
    public static let gff3 = Format(SF_FORMAT_GFF3)
    /// GTF features.
    public static let gtf = Format(SF_FORMAT_GTF)
    /// Variant Call Format.
    public static let vcf = Format(SF_FORMAT_VCF)
    /// Binary Call Format.
    public static let bcf = Format(SF_FORMAT_BCF)
    /// NumPy array.
    public static let npy = Format(SF_FORMAT_NPY)
    /// NumPy archive.
    public static let npz = Format(SF_FORMAT_NPZ)
    /// YAML configuration.
    public static let yaml = Format(SF_FORMAT_YAML)
    /// XML document.
    public static let xml = Format(SF_FORMAT_XML)
    /// GraphML document.
    public static let graphML = Format(SF_FORMAT_GRAPHML)
    /// Newick tree.
    public static let newick = Format(SF_FORMAT_NEWICK)
    /// Matrix Market matrix.
    public static let matrixMarket = Format(SF_FORMAT_MATRIX_MARKET)
    /// SQLite database.
    public static let sqlite = Format(SF_FORMAT_SQLITE)
    /// TAR archive.
    public static let tar = Format(SF_FORMAT_TAR)
    /// ZIP archive.
    public static let zip = Format(SF_FORMAT_ZIP)
    /// Arrow IPC file or stream.
    public static let arrow = Format(SF_FORMAT_ARROW)
    /// Apache Parquet file.
    public static let parquet = Format(SF_FORMAT_PARQUET)
    /// HDF5 file.
    public static let hdf5 = Format(SF_FORMAT_HDF5)
    /// NetCDF file.
    public static let netCDF = Format(SF_FORMAT_NETCDF)
    /// SAM alignments.
    public static let sam = Format(SF_FORMAT_SAM)
    /// BAM alignments.
    public static let bam = Format(SF_FORMAT_BAM)
    /// CRAM alignments.
    public static let cram = Format(SF_FORMAT_CRAM)
    /// GenBank records.
    public static let genBank = Format(SF_FORMAT_GENBANK)
    /// EMBL records.
    public static let embl = Format(SF_FORMAT_EMBL)
  }

  /// A comparison policy controlling how artifact ordering and content affect the digest.
  ///
  /// `.structural` applies to every format. The other modes apply only to record collections:
  /// `.orderIndependent` and `.sequenceMultiset` to FASTA, `.orderIndependent` and
  /// `.readMultiset` to FASTQ. Unsupported format/mode pairs are rejected when `digest(_:)`
  /// or `manifest(_:)` is called.
  public struct Mode: Sendable {
    /// Numeric mode identifier passed to the native engine.
    fileprivate let id: Int32

    /// Wraps a native mode identifier.
    private init(_ id: Int) { self.id = Int32(id) }

    /// Preserves format-defined ordering. Supported by every format.
    ///
    /// FASTA and FASTQ record order is significant; maps and other unordered containers keep
    /// their format-defined equivalence.
    public static let structural = Mode(SF_MODE_STRUCTURAL)
    /// Ignores FASTA or FASTQ record ordering while retaining headers and content.
    ///
    /// Supported for FASTA and FASTQ only.
    public static let orderIndependent = Mode(SF_MODE_ORDER_INDEPENDENT)
    /// Compares exact FASTA sequence multisets, ignoring headers and record order.
    ///
    /// Headers remain validated and appear as informational labels in the manifest, but they
    /// do not affect the fingerprint. Supported for FASTA only.
    public static let sequenceMultiset = Mode(SF_MODE_SEQUENCE_MULTISET)
    /// Compares exact FASTQ sequence/quality pairs, ignoring headers and record order.
    ///
    /// Supported for FASTQ only.
    public static let readMultiset = Mode(SF_MODE_READ_MULTISET)
  }

  /// Errors thrown when a fingerprint request cannot be completed.
  ///
  /// Each case carries a human-readable diagnostic message produced by the native engine or
  /// by this wrapper.
  public enum Failure: Error, Equatable {
    /// The request was malformed, such as a path containing a NUL byte or an unsupported
    /// format/mode combination.
    case invalidArgument(String)
    /// The artifact content could not be parsed or validated for the selected format.
    case invalidInput(String)
    /// An I/O failure occurred while the native engine read the artifact.
    case ioError(String)
    /// The native engine failed internally or produced an invalid result.
    case internalError(String)
  }

  /// A shared cancellation flag that can stop in-flight `digest(_:)` and `manifest(_:)` calls.
  ///
  /// Create a token, pass it to the fingerprinter's initializer, and call `cancel()` from any
  /// thread to interrupt a long-running native operation. The engine checks cancellation
  /// during parsing and hashing; a cancelled operation throws `CancellationError`.
  ///
  /// The token is thread-safe: the Rust token is protected internally, and each call retains
  /// it until the native operation finishes.
  public final class CancellationToken: @unchecked Sendable {
    /// Opaque pointer to the native cancellation token, freed in `deinit`.
    fileprivate let handle: OpaquePointer

    /// Creates an uncancelled token backed by a new native cancellation token.
    ///
    /// - Throws: `Failure.internalError` if the native token cannot be allocated.
    public init() throws {
      guard let handle = sf_cancel_token_new() else {
        throw Failure.internalError("Could not create a cancellation token")
      }
      self.handle = handle
    }

    /// Releases the native cancellation token.
    deinit { sf_cancel_token_free(handle) }

    /// Signals cancellation to every operation using this token.
    ///
    /// Calling this method more than once is safe; the token remains cancelled.
    public func cancel() { sf_cancel_token_cancel(handle) }

    /// Whether `cancel()` has been called on this token.
    public var isCancelled: Bool { sf_cancel_token_is_cancelled(handle) != 0 }
  }

  /// The artifact format passed to the native engine.
  private let format: Format
  /// The comparison mode passed to the native engine.
  private let mode: Mode
  /// FASTA reference bytes supplied to the engine for CRAM inputs; empty when unused.
  private let referenceFASTA: Data
  /// Optional cancellation token retained so its handle stays alive during native calls.
  private let cancellation: CancellationToken?

  /// Creates a fingerprinter configured for one format, mode, reference and cancellation token.
  ///
  /// The configuration is fixed for the value's lifetime. Invalid format/mode combinations
  /// are not rejected here; the native engine reports them when an operation runs.
  ///
  /// - Parameters:
  ///   - format: The artifact format to parse.
  ///   - mode: The comparison policy controlling ordering and content equivalence. Defaults to
  ///     `.structural`.
  ///   - referenceFASTA: FASTA reference bytes used by the CRAM reader when a file requires an
  ///     external reference. Defaults to empty, which supplies no reference.
  ///   - cancellation: Optional token shared with other threads to cancel in-flight work. The
  ///     fingerprinter retains the token. Defaults to `nil`.
  public init(
    format: Format, mode: Mode = .structural, referenceFASTA: Data = Data(),
    cancellation: CancellationToken? = nil
  ) {
    self.format = format
    self.mode = mode
    self.referenceFASTA = referenceFASTA
    self.cancellation = cancellation
  }

  /// Computes the 32-byte structural digest for an artifact.
  ///
  /// The digest is the BLAKE3 fingerprint root over the parsed artifact and its specification
  /// (format and mode), as produced by the Rust engine. A cancelled operation throws
  /// `CancellationError`.
  ///
  /// - Parameter input: The in-memory bytes or filesystem path to fingerprint.
  /// - Returns: Exactly 32 bytes of structural digest.
  /// - Throws: `CancellationError` if the token is cancelled before or during the call, or
  ///   `Failure` when the arguments are invalid, the artifact cannot be parsed, an I/O error
  ///   occurs, or the native engine fails internally.
  public func digest(_ input: Input) throws -> Data {
    var digest = Data(count: 32)
    try invoke(input) { options, error, capacity in
      digest.withUnsafeMutableBytes { output in
        let buffer = output.bindMemory(to: UInt8.self).baseAddress
        switch input {
        case .bytes(let data):
          return data.withUnsafeBytes { bytes in
            sf_fingerprint_bytes(
              bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, options, buffer, error,
              capacity)
          }
        case .path(let path):
          return sf_fingerprint_path(path, options, buffer, error, capacity)
        }
      }
    }
    return digest
  }

  /// Produces the JSON structural manifest for an artifact.
  ///
  /// The UTF-8 JSON document contains the fingerprint specification, the 32-byte `root_digest`
  /// and the root structural node tree with child identities and content digests.
  ///
  /// - Parameter input: The in-memory bytes or filesystem path to fingerprint.
  /// - Returns: The JSON-encoded manifest as Swift-owned bytes.
  /// - Throws: `CancellationError` if the token is cancelled before or during the call,
  ///   `Failure.internalError` if the engine returns an empty manifest, or `Failure` when the
  ///   arguments are invalid, the artifact cannot be parsed, an I/O error occurs, or the
  ///   native engine fails internally.
  public func manifest(_ input: Input) throws -> Data {
    var buffer = SfBuffer()
    defer { sf_buffer_free(buffer) }
    try invoke(input) { options, error, capacity in
      switch input {
      case .bytes(let data):
        return data.withUnsafeBytes { bytes in
          sf_manifest_bytes(
            bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, options, &buffer, error,
            capacity)
        }
      case .path(let path):
        return sf_manifest_path(path, options, &buffer, error, capacity)
      }
    }
    guard let bytes = buffer.data, buffer.len > 0 else {
      throw Failure.internalError("Empty manifest")
    }
    return Data(bytes: bytes, count: buffer.len)
  }

  /// Runs a native operation and maps its status code to Swift errors.
  ///
  /// Path inputs containing NUL bytes are rejected before the engine is called. The method
  /// assembles `SfOptions` with pointers borrowed from stored data, provides a 1024-byte error
  /// buffer, and converts a non-OK status into `CancellationError` or the matching `Failure`
  /// case using the buffer's NUL-terminated UTF-8 message.
  ///
  /// - Parameters:
  ///   - input: The input being processed, used to validate path bytes before the call.
  ///   - operation: The native call to execute. It receives a pointer to the populated
  ///     `SfOptions`, the base address and length of the error buffer, and returns an
  ///     `SF_STATUS_*` status code.
  /// - Throws: `Failure.invalidArgument` when a path contains a NUL byte, or the error mapped
  ///   from the native status code.
  private func invoke(
    _ input: Input,
    _ operation: (UnsafePointer<SfOptions>, UnsafeMutablePointer<CChar>?, Int) -> Int32
  ) throws {
    if case .path(let path) = input, path.utf8.contains(0) {
      throw Failure.invalidArgument("Paths cannot contain NUL bytes")
    }
    var error = [CChar](repeating: 0, count: 1024)
    let status = withExtendedLifetime(cancellation) {
      referenceFASTA.withUnsafeBytes { reference in
        let options = SfOptions(
          format: format.id, mode: mode.id, cancel_token: cancellation?.handle,
          reference_fasta: reference.bindMemory(to: UInt8.self).baseAddress,
          reference_fasta_len: reference.count)
        return withUnsafePointer(to: options) { pointer in
          error.withUnsafeMutableBufferPointer { operation(pointer, $0.baseAddress, $0.count) }
        }
      }
    }
    guard status != SF_STATUS_OK else { return }
    let bytes = error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    let message = String(validating: bytes, as: UTF8.self) ?? "Invalid UTF-8 in fingerprint error"
    switch Int(status) {
    case SF_STATUS_CANCELLED: throw CancellationError()
    case SF_STATUS_INVALID_ARGUMENT: throw Failure.invalidArgument(message)
    case SF_STATUS_INVALID_INPUT: throw Failure.invalidInput(message)
    case SF_STATUS_IO_ERROR: throw Failure.ioError(message)
    default: throw Failure.internalError(message)
    }
  }
}
