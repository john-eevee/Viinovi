import Foundation

/// The deterministic part layout for one multipart upload.
///
/// Use a stable layout across retries. Increase the part size for very large files
/// so that even the largest supported object fits within the S3 part limit.
///
/// The layout depends only on `byteCount`, so every retry and restart computes the same
/// part size, part count and byte ranges.
package struct MultipartPlan: Sendable {
  /// The largest object size uploaded with a single presigned PUT, in bytes (5 GiB).
  ///
  /// Uploads at or below this limit use `SignedUpload`; larger uploads use multipart.
  static let singlePutLimit: UInt64 = 5 * 1024 * 1024 * 1024
  /// The largest object size accepted by a multipart plan, in bytes.
  ///
  /// This equals `singlePutLimit * 10_000`, the capacity of 10,000 parts. Provider object-size
  /// limits may be lower, and upload requests enforce this bound through
  /// `ArtifactUpload.isValid`.
  static let maximumSize = singlePutLimit * 10_000
  /// The total size of the object in bytes.
  let byteCount: UInt64
  /// The maximum size of each part in bytes, except the final part which may be shorter.
  ///
  /// The value is always a whole number of MiB and at least 64 MiB.
  package let partSize: UInt64
  /// The number of parts needed, computed as `ceil(byteCount / partSize)`.
  ///
  /// The count is at most 10,000 when `byteCount` is within `maximumSize`. A zero-byte object
  /// has a part count of zero.
  package let partCount: Int

  /// Creates a plan for an object with the given byte count.
  ///
  /// Chooses the smallest whole-MiB part size of at least 64 MiB that keeps the part count at
  /// or below 10,000. The initializer itself does not reject sizes above `maximumSize`.
  ///
  /// - Parameter byteCount: The total object size in bytes.
  package init(byteCount: UInt64) {
    let mebibyte: UInt64 = 1024 * 1024
    let minimum = (byteCount + 9999) / 10_000
    partSize = max(64 * mebibyte, ((minimum + mebibyte - 1) / mebibyte) * mebibyte)
    partCount = Int((byteCount + partSize - 1) / partSize)
    self.byteCount = byteCount
  }

  /// Returns the half-open byte range for a one-based part number.
  ///
  /// Offsets are measured from the start of the object. Every part except the last spans
  /// `partSize` bytes; the last ends at `byteCount` and may be shorter.
  ///
  /// - Parameter number: The one-based part number, from `1` through `partCount`.
  /// - Returns: The zero-based byte range belonging to that part.
  /// - Throws: `UploadError.invalidRequest` when `number` is outside `1...partCount`.
  package func range(for number: Int) throws -> Range<UInt64> {
    guard (1...partCount).contains(number) else { throw UploadError.invalidRequest }
    let offset = UInt64(number - 1) * partSize
    return offset..<min(offset + partSize, byteCount)
  }
}

/// Durable provider state for one active S3 multipart upload.
///
/// Stored with the pending upload reservation so progress, completion and abort can address
/// the same provider-side upload after a restart.
package struct MultipartSession: Codable, Sendable {
  /// The provider-assigned multipart upload identifier, such as an S3 `UploadId`.
  package let providerID: String
  /// The pinned location of the assembled object, or `nil` before assembly.
  ///
  /// Once assembly succeeds, persisting this location lets completion retry verification
  /// against the same immutable version instead of assembling the parts again.
  package var location: ArtifactLocation?

  package init(providerID: String, location: ArtifactLocation? = nil) {
    self.providerID = providerID
    self.location = location
  }
}

/// Client-facing layout and progress for a multipart upload.
///
/// Returned when a multipart upload begins and from progress requests. Clients use it to
/// determine which parts still need uploading and whether completion can be retried.
package struct MultipartGrant: Codable, Sendable {
  /// The upload reservation identifier used to request parts, inspect progress, complete or
  /// abort the upload.
  let uploadID: UUID
  /// The planned maximum size of each part in bytes, as computed by `MultipartPlan`.
  let partSize: UInt64
  /// The total number of parts in the planned layout.
  let partCount: Int
  /// The one-based numbers of parts already stored with the expected size, in ascending order.
  ///
  /// Parts with an unexpected size are omitted so clients upload a replacement.
  let uploadedParts: [Int]
  /// Whether the multipart object has been assembled and its pinned version saved.
  ///
  /// When `true`, clients skip part uploads and retry completion.
  let assembled: Bool
}

/// A presigned URL authorizing the upload of one multipart part.
///
/// The URL grants a PUT for the exact byte slice described by `offset` and `byteCount`.
package struct SignedPart: Codable, Sendable {
  /// The presigned URL to send the PUT request to.
  package let url: URL
  /// The one-based part number this URL uploads.
  let partNumber: Int
  /// The zero-based byte offset of the part within the complete file.
  package let offset: UInt64
  /// The exact number of bytes to upload for this part.
  ///
  /// This is `partSize` except for the final part, which may be shorter.
  package let byteCount: UInt64
  /// The lifetime of the signed URL in seconds from when it was issued.
  let expiresInSeconds: Int

  package init(
    url: URL, partNumber: Int, offset: UInt64, byteCount: UInt64, expiresInSeconds: Int
  ) {
    self.url = url
    self.partNumber = partNumber
    self.offset = offset
    self.byteCount = byteCount
    self.expiresInSeconds = expiresInSeconds
  }
}

/// The result of an upload request satisfied by an existing verified blob.
///
/// No bytes are transferred. The catalog checks the stored blob and registers a new artifact
/// alias bound to the same pinned location.
package struct ReusedUpload: Codable, Sendable {
  /// The logical identifier of the new artifact registration that aliases the reused blob.
  let artifactID: UUID
  /// Whether an existing verified blob was reused without a transfer.
  ///
  /// This response is only produced for a reuse, so the value is always `true`.
  let reused: Bool
}

/// The client's next action after starting an upload.
///
/// A grant is either a completed reuse result, a signed single PUT, or a multipart progress
/// grant. Each case encodes as the associated value's flat JSON object without a case-name
/// wrapper, matching the HTTP response shape returned by the upload routes.
package enum UploadGrant: Encodable, Sendable {
  /// An existing verified blob was reused and the import is already registered.
  case reused(ReusedUpload)
  /// The file is at or below the single-PUT limit and must be uploaded with the signed PUT.
  case single(SignedUpload)
  /// The file exceeds the single-PUT limit and must be uploaded in multipart parts.
  case multipart(MultipartGrant)

  /// The identifier associated with this grant.
  ///
  /// For a reused grant this is the new artifact ID; for single and multipart grants it is the
  /// upload reservation ID, which becomes the artifact ID when the upload completes.
  package var uploadID: UUID {
    switch self {
    case .reused(let result): result.artifactID
    case .single(let grant): grant.uploadID
    case .multipart(let grant): grant.uploadID
    }
  }

  /// Encodes the associated payload directly into the encoder.
  ///
  /// The case name is omitted so each grant variant encodes as one flat JSON object.
  ///
  /// - Parameter encoder: The encoder receiving the payload fields.
  /// - Throws: An error thrown by the associated value's `Encodable` implementation.
  package func encode(to encoder: Encoder) throws {
    switch self {
    case .reused(let result): try result.encode(to: encoder)
    case .single(let grant): try grant.encode(to: encoder)
    case .multipart(let grant): try grant.encode(to: encoder)
    }
  }
}
