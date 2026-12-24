import Foundation
import StructuralFingerprint

/// Synchronous structural fingerprinting for an artifact in memory or on disk.
public struct Fingerprinter: Sendable {
  public enum Input: Sendable {
    case bytes(Data)
    case path(String)
  }

  public struct Format: Sendable {
    fileprivate let id: Int32

    private init(_ id: Int) { self.id = Int32(id) }

    public static let fasta = Format(SF_FORMAT_FASTA)
    public static let json = Format(SF_FORMAT_JSON)
    public static let fastq = Format(SF_FORMAT_FASTQ)
    public static let csv = Format(SF_FORMAT_CSV)
    public static let tsv = Format(SF_FORMAT_TSV)
    public static let jsonLines = Format(SF_FORMAT_JSON_LINES)
    public static let toml = Format(SF_FORMAT_TOML)
    public static let bed = Format(SF_FORMAT_BED)
    public static let gff3 = Format(SF_FORMAT_GFF3)
    public static let gtf = Format(SF_FORMAT_GTF)
    public static let vcf = Format(SF_FORMAT_VCF)
    public static let bcf = Format(SF_FORMAT_BCF)
    public static let npy = Format(SF_FORMAT_NPY)
    public static let npz = Format(SF_FORMAT_NPZ)
    public static let yaml = Format(SF_FORMAT_YAML)
    public static let xml = Format(SF_FORMAT_XML)
    public static let graphML = Format(SF_FORMAT_GRAPHML)
    public static let newick = Format(SF_FORMAT_NEWICK)
    public static let matrixMarket = Format(SF_FORMAT_MATRIX_MARKET)
    public static let sqlite = Format(SF_FORMAT_SQLITE)
    public static let tar = Format(SF_FORMAT_TAR)
    public static let zip = Format(SF_FORMAT_ZIP)
    public static let arrow = Format(SF_FORMAT_ARROW)
    public static let parquet = Format(SF_FORMAT_PARQUET)
    public static let hdf5 = Format(SF_FORMAT_HDF5)
    public static let netCDF = Format(SF_FORMAT_NETCDF)
    public static let sam = Format(SF_FORMAT_SAM)
    public static let bam = Format(SF_FORMAT_BAM)
    public static let cram = Format(SF_FORMAT_CRAM)
    public static let genBank = Format(SF_FORMAT_GENBANK)
    public static let embl = Format(SF_FORMAT_EMBL)
  }

  public struct Mode: Sendable {
    fileprivate let id: Int32

    private init(_ id: Int) { self.id = Int32(id) }

    public static let structural = Mode(SF_MODE_STRUCTURAL)
    public static let orderIndependent = Mode(SF_MODE_ORDER_INDEPENDENT)
    public static let sequenceMultiset = Mode(SF_MODE_SEQUENCE_MULTISET)
    public static let readMultiset = Mode(SF_MODE_READ_MULTISET)
  }

  public enum Failure: Error, Equatable {
    case invalidArgument(String)
    case invalidInput(String)
    case ioError(String)
    case internalError(String)
  }

  /// The Rust token is thread-safe. Each call retains it until the native operation finishes.
  public final class CancellationToken: @unchecked Sendable {
    fileprivate let handle: OpaquePointer

    public init() throws {
      guard let handle = sf_cancel_token_new() else {
        throw Failure.internalError("Could not create a cancellation token")
      }
      self.handle = handle
    }

    deinit { sf_cancel_token_free(handle) }

    public func cancel() { sf_cancel_token_cancel(handle) }

    public var isCancelled: Bool { sf_cancel_token_is_cancelled(handle) != 0 }
  }

  private let format: Format
  private let mode: Mode
  private let referenceFASTA: Data
  private let cancellation: CancellationToken?

  public init(
    format: Format, mode: Mode = .structural, referenceFASTA: Data = Data(),
    cancellation: CancellationToken? = nil
  ) {
    self.format = format
    self.mode = mode
    self.referenceFASTA = referenceFASTA
    self.cancellation = cancellation
  }

  /// Return the 32-byte structural digest. A cancelled operation throws CancellationError.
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

  /// Return the JSON manifest as Swift-owned bytes.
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
