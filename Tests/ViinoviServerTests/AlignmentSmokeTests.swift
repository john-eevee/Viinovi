#if os(Linux) && arch(x86_64)
  import Crypto
  import Foundation
  import Testing

  @testable import ViinoviAdapters
  @testable import ViinoviCore

  extension WorkflowOrchestratorTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VIINOVI_ALIGNMENT_SMOKE"] == "1"))
    func minimap2AlignmentSmoke() async throws {
      let bucket = FingerprintBucket(objects: [:])
      let result = try await runGuest(
        workflow: "Tests/Fixtures/alignment.pkl", archive: "virtiofs-alignment.cpio.gz",
        inputs: alignmentInputs(), bucket: bucket)
      let sam = try #require(result.outputs["alignments"]?.files["reads.sam"])
      #expect(result.steps["summarize"]?.inputs["sam"]?.files["reads.sam"] == sam)
      let bytes = try #require(await bucket.objects[sam.handle.blob.location.key])
      try checkAlignments(bytes)
      let reference = try #require(sam.fingerprint)
      #expect(reference.profile.format == "sam")
      #expect(reference.artifactDigest == sam.handle.blob.digest)
      #expect(sam.handle.blob.digest.bytes == Data(SHA256.hash(data: bytes)))
      let saved = try #require(await bucket.objects[reference.blob.location.key])
      let fingerprint = try JSONDecoder().decode(StructuralFingerprintFile.self, from: saved)
      #expect(fingerprint.rootDigest == (try Fingerprinter(format: .sam).digest(.bytes(bytes))))
      let counts = try #require(result.outputs["counts"]?.files["counts"])
      let expected = Data("mapped,unmapped\n3,1\n".utf8)
      #expect(await bucket.objects[counts.handle.blob.location.key] == expected)
      #expect(counts.fingerprint?.profile.format == "csv")
    }

    // Generate a reproducible, synthetic reference with unique 150-base windows.
    private func alignmentInputs() -> PortFiles<Data> {
      let bases = Array("ACGT")
      let reference = (0..<256).flatMap { block in
        SHA256.hash(data: Data("viinovi-\(block)".utf8)).map { bases[Int($0) % 4] }
      }
      let forward = Array(reference[500..<650])
      let complement = Dictionary(uniqueKeysWithValues: zip(bases, bases.reversed()))
      let reverse = reference[2000..<2150].reversed().compactMap { complement[$0] }
      var mismatch = Array(reference[5000..<5150])
      mismatch[75] = mismatch[75] == "A" ? "C" : "A"
      let reads = [
        ("forward", forward), ("reverse", reverse), ("mismatch", mismatch),
        ("unmapped", Array(repeating: Character("N"), count: 150)),
      ]
      let fastq: String = reads.map { name, sequence in
        let quality = String(repeating: "I", count: sequence.count)
        return "@\(name)\n\(String(sequence))\n+\n\(quality)\n"
      }.joined(separator: "")
      let fasta: String = ">synthetic\n\(String(reference))\n"
      return [
        "reference": ["reference.fa": Data(fasta.utf8)],
        "reads": ["reads.fastq": Data(fastq.utf8)],
      ]
    }

    private func checkAlignments(_ bytes: Data) throws {
      let sam = try #require(String(bytes: bytes, encoding: .utf8))
      let lines = sam.split(separator: "\n")
      #expect(lines.contains { $0.hasPrefix("@PG\t") && $0.contains("PN:minimap2") })
      let records = lines.filter { !$0.hasPrefix("@") }.map { $0.split(separator: "\t") }
      try #require(records.count == 4)
      for fields in records {
        try #require(fields.count >= 11)
        switch fields[0] {
        case "forward": #expect(fields[1] == "0" && fields[3] == "501")
        case "reverse": #expect(fields[1] == "16" && fields[3] == "2001")
        case "mismatch": #expect(fields[1] == "0" && fields[3] == "5001")
        case "unmapped":
          #expect(fields[1] == "4" && fields[2] == "*" && fields[5] == "*")
          continue
        default: Issue.record("Unexpected read \(fields[0])")
        }
        #expect(fields[2] == "synthetic")
        #expect(fields[5] == "150M")
        #expect(fields.contains(fields[0] == "mismatch" ? "NM:i:1" : "NM:i:0"))
      }
      #expect(Set(records.map { $0[0] }) == ["forward", "reverse", "mismatch", "unmapped"])
    }
  }
#endif
