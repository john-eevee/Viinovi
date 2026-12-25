import AsyncHTTPClient
import Foundation
import FoundationXML
import SotoSignerV4

extension S3ArtifactStorage {
  func startMultipart(_ id: ArtifactID) async throws -> MultipartSession {
    let response = try await request(
      .POST, key: objectKey(id), query: [.init(name: "uploads", value: "")]
    )
    let root = try await xml(response, expecting: "InitiateMultipartUploadResult")
    let providerID = try field("UploadId", in: root)
    return MultipartSession(providerID: providerID)
  }

  func signPart(
    _ id: ArtifactID, session: MultipartSession, plan: MultipartPlan, number: Int
  ) throws -> SignedPart {
    let range = try plan.range(for: number)
    let url = try objectURL(
      key: objectKey(id),
      query: [
        .init(name: "uploadId", value: session.providerID),
        .init(name: "partNumber", value: String(number)),
      ])
    return SignedPart(
      url: signer.signURL(
        url: url, method: .PUT, body: .unsignedPayload, expires: .seconds(Int64(ttl))
      ),
      partNumber: number, offset: range.lowerBound, byteCount: range.upperBound - range.lowerBound,
      expiresInSeconds: ttl
    )
  }

  /// S3 is the source of truth for resume. A part with the wrong size is
  /// missing for our purposes and can be replaced using a fresh signed URL.
  func listParts(
    _ id: ArtifactID, session: MultipartSession, plan: MultipartPlan
  ) async throws -> [UploadedPart] {
    var parts: [UploadedPart] = []
    var marker = 0
    while true {
      var query = [URLQueryItem(name: "uploadId", value: session.providerID)]
      if marker > 0 { query.append(.init(name: "part-number-marker", value: String(marker))) }
      let response = try await request(.GET, key: objectKey(id), query: query)
      let root = try await xml(response, expecting: "ListPartsResult")
      let page = try root.elements(forName: "Part").map { try parsePart($0, plan: plan) }
      guard page.count <= 1000 else { throw S3Error.invalidMetadata }
      for part in page {
        guard part.number > marker else { throw S3Error.invalidMetadata }
        marker = part.number
        let range = try plan.range(for: part.number)
        if part.size == range.upperBound - range.lowerBound { parts.append(part) }
      }
      let truncated = try field("IsTruncated", in: root)
      if truncated == "false" { return parts }
      guard truncated == "true", !page.isEmpty,
        Int(try field("NextPartNumberMarker", in: root)) == marker
      else { throw S3Error.invalidMetadata }
    }
  }

  private func parsePart(_ element: XMLElement, plan: MultipartPlan) throws -> UploadedPart {
    guard let number = Int(try field("PartNumber", in: element)),
      (1...plan.partCount).contains(number), let size = UInt64(try field("Size", in: element))
    else { throw S3Error.invalidMetadata }
    return UploadedPart(number: number, size: size, etag: try field("ETag", in: element))
  }

  func assemble(
    _ id: ArtifactID, session: MultipartSession, plan: MultipartPlan
  ) async throws -> ArtifactLocation {
    let key = objectKey(id)
    let parts: [UploadedPart]
    do {
      parts = try await listParts(id, session: session, plan: plan)
    } catch S3Error.missingObject {
      return try await recoverAssembly(id)
    }
    guard parts.count == plan.partCount else { throw UploadError.incomplete }
    let manifest = XMLElement(name: "CompleteMultipartUpload")
    for part in parts {
      let entry = XMLElement(name: "Part")
      entry.addChild(XMLElement(name: "PartNumber", stringValue: String(part.number)))
      entry.addChild(XMLElement(name: "ETag", stringValue: part.etag))
      manifest.addChild(entry)
    }
    let response = try await request(
      .POST, key: key, query: [.init(name: "uploadId", value: session.providerID)],
      body: Data(manifest.xmlString.utf8)
    )
    // S3 can send an XML error in an HTTP 200 response.
    _ = try await xml(response, expecting: "CompleteMultipartUploadResult")
    return try location(key: key, headers: response.headers)
  }

  /// The key is unique to this reservation. A recovered version still has to
  /// pass the full byte count and SHA-256 checks before publication.
  func recoverAssembly(_ id: ArtifactID) async throws -> ArtifactLocation {
    let key = objectKey(id)
    let response = try await request(.HEAD, key: key)
    return try location(key: key, headers: response.headers)
  }

  func abort(_ id: ArtifactID, session: MultipartSession) async throws {
    _ = try await request(
      .DELETE, key: objectKey(id), query: [.init(name: "uploadId", value: session.providerID)]
    )
  }

  private func xml(
    _ response: HTTPClientResponse, expecting name: String
  ) async throws -> XMLElement {
    let body = try await response.body.collect(upTo: 2 * 1024 * 1024)
    // Reject DTDs before parsing. FoundationXML's dtd getter traps on Linux
    // when the document has no DTD, including ordinary S3 responses.
    guard let text = String(bytes: body.readableBytesView, encoding: .utf8),
      !text.contains("<!DOCTYPE"),
      let document = try? XMLDocument(
        xmlString: text, options: [.nodeLoadExternalEntitiesNever]
      ), let root = document.rootElement(), root.localName == name
    else { throw S3Error.invalidMetadata }
    return root
  }

  private func field(_ name: String, in element: XMLElement) throws -> String {
    guard let value = element.elements(forName: name).first?.stringValue, !value.isEmpty else {
      throw S3Error.invalidMetadata
    }
    return value
  }
}
