import AsyncHTTPClient
import Foundation
import FoundationXML
import SotoSignerV4
import ViinoviCore

extension S3ArtifactStorage {
  /// Starts a new S3 multipart upload for an artifact object.
  ///
  /// Sends `POST` to the artifact's object key with the `uploads` query parameter and reads
  /// the `UploadId` from the `InitiateMultipartUploadResult` response. Persist the returned
  /// session with the pending upload reservation so later part signing, part listing,
  /// assembly and abort all address the same provider-side upload after a restart.
  ///
  /// - Parameter id: The reservation identifier used to derive the object key.
  /// - Returns: A session carrying the provider-assigned upload identifier.
  /// - Throws: `S3Error.invalidLocation` when the key or URL cannot be formed,
  ///   `.missingObject` when the provider reports 404, `.uploadMismatch` for 409 or 412,
  ///   `.invalidMetadata` when the response is not valid UTF-8, contains a DTD, is not a
  ///   parseable `InitiateMultipartUploadResult` document, or omits `UploadId`,
  ///   `.unavailable` for transport failures or other statuses, or `CancellationError` when
  ///   the task is cancelled.
  package func startMultipart(_ id: ArtifactID) async throws -> MultipartSession {
    let response = try await request(
      .POST, key: objectKey(id), query: [.init(name: "uploads", value: "")]
    )
    let root = try await xml(response, expecting: "InitiateMultipartUploadResult")
    let providerID = try field("UploadId", in: root)
    return MultipartSession(providerID: providerID)
  }

  /// Issues a presigned upload URL for one multipart part.
  ///
  /// The URL addresses the reservation's object key with `uploadId` and `partNumber` query
  /// parameters. It authorizes a single `PUT` with an unsigned payload for `ttl` seconds,
  /// so the caller must upload exactly the part's byte range and must not change the signed
  /// URL's target. Part numbers are one-based.
  ///
  /// - Parameters:
  ///   - id: The reservation identifier used to derive the object key.
  ///   - session: The active multipart session holding the provider upload ID.
  ///   - plan: The deterministic part layout used to look up the part's byte range.
  ///   - number: The one-based part number to sign, from `1` through `plan.partCount`.
  /// - Returns: The presigned PUT URL, part number, start offset, expected byte count and
  ///   URL lifetime in seconds.
  /// - Throws: `UploadError.invalidRequest` when `number` is outside `1...plan.partCount`,
  ///   or `S3Error.invalidLocation` when the object URL cannot be formed.
  package func signPart(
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

  /// Lists the parts the provider has accepted for a multipart upload.
  ///
  /// Pages through `ListPartsResult` responses using `part-number-marker` until
  /// `IsTruncated` is `"false"`. Only parts whose reported size equals the plan's expected
  /// range length are returned, in strictly ascending part-number order. S3 is the source
  /// of truth for resume. A part with the wrong size is missing for our purposes and can be
  /// replaced using a fresh signed URL.
  ///
  /// The part list is deleted by S3 once assembly succeeds; callers treat
  /// `S3Error.missingObject` as a sign that assembly may already have happened.
  ///
  /// - Parameters:
  ///   - id: The reservation identifier used to derive the object key.
  ///   - session: The active multipart session holding the provider upload ID.
  ///   - plan: The deterministic part layout used to validate part numbers and sizes.
  /// - Returns: The accepted parts with sizes matching their planned ranges.
  /// - Throws: `S3Error.invalidMetadata` when a page exceeds 1,000 parts, part numbers are
  ///   not strictly increasing, a page fails to parse, or truncation markers are
  ///   inconsistent; `S3Error.invalidLocation`, `.missingObject`, `.uploadMismatch`,
  ///   `.unavailable` from the list request; or `CancellationError` when the task is
  ///   cancelled.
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

  /// Parses one `<Part>` element from a `ListPartsResult` response.
  ///
  /// - Parameters:
  ///   - element: The `<Part>` element containing `PartNumber`, `Size` and `ETag`.
  ///   - plan: The part layout whose part count bounds the accepted part numbers.
  /// - Returns: The parsed part with its number, size and ETag.
  /// - Throws: `S3Error.invalidMetadata` when `PartNumber` or `Size` is missing or invalid,
  ///   when the part number is outside `1...plan.partCount`, or when `ETag` is absent or
  ///   empty.
  private func parsePart(_ element: XMLElement, plan: MultipartPlan) throws -> UploadedPart {
    guard let number = Int(try field("PartNumber", in: element)),
      (1...plan.partCount).contains(number), let size = UInt64(try field("Size", in: element))
    else { throw S3Error.invalidMetadata }
    return UploadedPart(number: number, size: size, etag: try field("ETag", in: element))
  }

  /// Assembles an uploaded multipart object into a pinned S3 version.
  ///
  /// Lists the accepted parts first. If the part list is gone because S3 deleted it after
  /// an earlier assembly whose response was lost, recovers the assembled object with
  /// `recoverAssembly(_:)` instead. Otherwise requires every planned part to be present,
  /// builds a `CompleteMultipartUpload` manifest from the accepted part numbers and ETags,
  /// and posts it to the object key with the `uploadId` query parameter.
  ///
  /// Completion can return an XML error inside an HTTP 200 response, so the response body
  /// is parsed as `CompleteMultipartUploadResult` before the location is accepted. The
  /// returned location is not yet byte-verified; the caller must stream and hash that exact
  /// pinned version before publishing the artifact.
  ///
  /// - Parameters:
  ///   - id: The reservation identifier used to derive the object key.
  ///   - session: The active multipart session holding the provider upload ID.
  ///   - plan: The deterministic part layout used to verify completeness.
  /// - Returns: The pinned location of the assembled object version.
  /// - Throws: `UploadError.incomplete` when the accepted part count does not match the
  ///   plan, `S3Error.missingVersion` when the complete response carries no usable version
  ///   header, and `S3Error` list, request, XML parsing or location errors (`invalidLocation`,
  ///   `.missingObject`, `.uploadMismatch`, `.invalidMetadata`, `.unavailable`), or
  ///   `CancellationError` when the task is cancelled.
  package func assemble(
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

  /// Recovers the pinned location of an object whose assembly completed.
  ///
  /// Issues a `HEAD` for the artifact's object key and builds a pinned location from the
  /// `x-amz-version-id` response header. The key is unique to this reservation. A recovered
  /// version still has to pass the full byte count and SHA-256 checks before publication,
  /// because this only observes the latest version returned by the provider.
  ///
  /// - Parameter id: The reservation identifier used to derive the object key.
  /// - Returns: The pinned location of the observed object version.
  /// - Throws: `S3Error.missingVersion` when the response has no usable version header,
  ///   `.missingObject` when the object is absent, `.invalidLocation` when the key or URL
  ///   cannot be formed, `.unavailable` for transport or unexpected status failures, or
  ///   `CancellationError` when the task is cancelled.
  package func recoverAssembly(_ id: ArtifactID) async throws -> ArtifactLocation {
    let key = objectKey(id)
    let response = try await request(.HEAD, key: key)
    return try location(key: key, headers: response.headers)
  }

  /// Aborts an unfinished multipart upload and discards its stored parts.
  ///
  /// Sends `DELETE` to the object key with the `uploadId` query parameter so S3 stops
  /// billing for the incomplete upload. The reservation row is not touched here; callers
  /// remove it after the provider upload is aborted.
  ///
  /// - Parameters:
  ///   - id: The reservation identifier used to derive the object key.
  ///   - session: The active multipart session holding the provider upload ID.
  /// - Throws: `S3Error.invalidLocation` when the key or URL cannot be formed,
  ///   `.missingObject` when the provider reports 404, `.uploadMismatch` for 409 or 412,
  ///   `.unavailable` for transport failures or other statuses, or `CancellationError` when
  ///   the task is cancelled.
  package func abort(_ id: ArtifactID, session: MultipartSession) async throws {
    _ = try await request(
      .DELETE, key: objectKey(id), query: [.init(name: "uploadId", value: session.providerID)]
    )
  }

  /// Parses an XML response body and verifies its root element name.
  ///
  /// Reads at most 2 MiB from the response body, decodes it as UTF-8 and rejects bodies
  /// containing `<!DOCTYPE` before parsing. DTDs are rejected because FoundationXML's
  /// `dtd` getter traps on Linux when the document has no DTD, including ordinary S3
  /// responses. External entity loading is disabled while parsing.
  ///
  /// - Parameters:
  ///   - response: The response whose unread body is collected and parsed.
  ///   - name: The required local name of the document's root element.
  /// - Returns: The root element of the parsed document.
  /// - Throws: A body-collection error when the response exceeds 2 MiB,
  ///   `S3Error.invalidMetadata` when the body is not valid UTF-8, contains a DTD, is not
  ///   parseable XML, has no root element, or has a root element whose local name is not
  ///   `name`.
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

  /// Reads the first nonempty child element with the given name.
  ///
  /// - Parameters:
  ///   - name: The local element name to look up among the parent's children.
  ///   - element: The parent element whose first matching child is read.
  /// - Returns: The matching child's string value, which is guaranteed nonempty.
  /// - Throws: `S3Error.invalidMetadata` when no child with `name` exists or its string value
  ///   is `nil` or empty.
  private func field(_ name: String, in element: XMLElement) throws -> String {
    guard let value = element.elements(forName: name).first?.stringValue, !value.isEmpty else {
      throw S3Error.invalidMetadata
    }
    return value
  }
}

extension S3ArtifactStorage: UploadStorage {
  package var namespace: String { bucket.absoluteString }

  package func uploadedParts(
    _ id: ArtifactID, session: MultipartSession, plan: MultipartPlan
  ) async throws -> [Int]? {
    do {
      return try await listParts(id, session: session, plan: plan).map(\.number)
    } catch S3Error.missingObject {
      return nil
    }
  }
}

/// A part reported by the storage provider for an active multipart upload.
///
/// Used when listing stored parts to resume an upload and when building the assembly manifest.
struct UploadedPart: Sendable {
  /// The one-based part number.
  let number: Int
  /// The number of bytes reported for the uploaded part.
  let size: UInt64
  /// The provider-supplied ETag used to identify this part during assembly.
  let etag: String
}
