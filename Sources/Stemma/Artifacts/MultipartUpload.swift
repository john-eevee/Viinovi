import Foundation

/// Use a stable layout across retries. Increase the part size for very large files
/// so that even the largest supported object fits within the S3 part limit.
struct MultipartPlan: Sendable {
  static let singlePutLimit: UInt64 = 5 * 1024 * 1024 * 1024
  static let maximumSize = singlePutLimit * 10_000
  let byteCount: UInt64
  let partSize: UInt64
  let partCount: Int

  init(byteCount: UInt64) {
    let mebibyte: UInt64 = 1024 * 1024
    let minimum = (byteCount + 9999) / 10_000
    partSize = max(64 * mebibyte, ((minimum + mebibyte - 1) / mebibyte) * mebibyte)
    partCount = Int((byteCount + partSize - 1) / partSize)
    self.byteCount = byteCount
  }

  func range(for number: Int) throws -> Range<UInt64> {
    guard (1...partCount).contains(number) else { throw UploadError.invalidRequest }
    let offset = UInt64(number - 1) * partSize
    return offset..<min(offset + partSize, byteCount)
  }
}

struct MultipartSession: Codable, Sendable {
  let providerID: String
  var location: ArtifactLocation?
}

struct MultipartGrant: Codable, Sendable {
  let uploadID: UUID
  let partSize: UInt64
  let partCount: Int
  let uploadedParts: [Int]
  let assembled: Bool
}

struct SignedPart: Codable, Sendable {
  let url: URL
  let partNumber: Int
  let offset: UInt64
  let byteCount: UInt64
  let expiresInSeconds: Int
}

struct ReusedUpload: Codable, Sendable {
  let artifactID: UUID
  let reused: Bool
}

enum UploadGrant: Encodable, Sendable {
  case reused(ReusedUpload)
  case single(SignedUpload)
  case multipart(MultipartGrant)

  var uploadID: UUID {
    switch self {
    case .reused(let result): result.artifactID
    case .single(let grant): grant.uploadID
    case .multipart(let grant): grant.uploadID
    }
  }

  func encode(to encoder: Encoder) throws {
    switch self {
    case .reused(let result): try result.encode(to: encoder)
    case .single(let grant): try grant.encode(to: encoder)
    case .multipart(let grant): try grant.encode(to: encoder)
    }
  }
}

struct UploadedPart: Sendable {
  let number: Int
  let size: UInt64
  let etag: String
}
