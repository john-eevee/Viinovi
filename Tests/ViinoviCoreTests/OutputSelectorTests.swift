import Testing

@testable import ViinoviCore

@Suite("Output selectors")
struct OutputSelectorTests {
  @Test(arguments: [
    "", " ", "/absolute", "./file", "../file", "results/../file", "a//b", "a/",
    "**/file", "a/**.csv", "a*/file", "a?/file", "a/\0b",
  ])
  func rejectsUnsafeGlob(_ glob: String) {
    #expect(OutputSelector(port: "data", glob: glob) == nil)
  }

  @Test func matchesOnlyTheFinalFilename() throws {
    let literal = try #require(OutputSelector(port: "a*.txt", glob: nil))
    #expect(literal.matches("a*.txt"))
    #expect(!literal.matches("abc.txt"))
    let pattern = try #require(OutputSelector(port: "data", glob: "results/a?*.csv"))
    #expect(pattern.matches("a1.csv"))
    #expect(pattern.matches("a123.csv"))
    #expect(!pattern.matches("a.csv"))
    #expect(!pattern.matches("A123.csv"))
    #expect(!pattern.matches("a123.CSV"))
  }

}
