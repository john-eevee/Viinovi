import Testing

@testable import ViinoviCore

@Test func maximumMultipartSizeFitsTenThousandParts() throws {
  let maxSize = MultipartPlan.maximumSize
  let maximum = MultipartPlan(byteCount: maxSize)
  #expect(maximum.partCount == 10_000)
  #expect(maximum.partSize == MultipartPlan.singlePutLimit)
  #expect(try maximum.range(for: 10_000).upperBound == maxSize)
}
