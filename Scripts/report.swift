import Foundation

struct ReportError: Error, CustomStringConvertible {
  let description: String
}

func run(_ arguments: [String]) throws -> (output: Data, status: Int32) {
  let process = Process()
  let pipe = Pipe()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
  process.arguments = arguments
  process.standardOutput = pipe
  try process.run()
  // Drain stdout before waiting so a large lint report cannot block the child.
  let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
  process.waitUntilExit()
  return (output, process.terminationStatus)
}

func printScore(_ label: String, count: Int, total: Int) {
  let percentage = String(format: "%.2f", 100 * Double(count) / Double(total))
  print("\(label): \(count)/\(total) (\(percentage)%)")
}

struct Coverage: Decodable {
  struct Summary: Decodable {
    let lines: Lines
  }

  struct File: Decodable {
    let filename: String
    let summary: Summary
  }

  struct Export: Decodable {
    let files: [File]
  }

  let data: [Export]
}

struct Lines: Codable {
  let count: Int
  let covered: Int
  let percent: Double
}

struct Report: Encodable {
  let covered: Int
  let total: Int
  let files: [String: Lines]
}

func loadCoverage() throws -> Coverage {
  let result = try run(["swift", "test", "--force-resolved-versions", "--show-codecov-path"])
  guard result.status == 0,
    let path = String(bytes: result.output, encoding: .utf8)?.trimmingCharacters(in: .newlines),
    !path.isEmpty
  else {
    throw ReportError(description: "Could not locate the SwiftPM coverage report")
  }

  // SwiftPM exports only one test bundle. The server tests link all backend
  // targets, and the merged profile includes the runs from both test bundles.
  let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
  let products = directory.deletingLastPathComponent()
  #if os(macOS)
    let tool = ["xcrun", "llvm-cov"]
    let binary = "ViinoviServerTests.xctest/Contents/MacOS/ViinoviServerTests"
  #else
    let swift = try run(["mise", "which", "swift"])
    guard swift.status == 0,
      let executable = String(bytes: swift.output, encoding: .utf8)?
        .trimmingCharacters(in: .newlines)
    else { throw ReportError(description: "Could not locate the Swift toolchain") }
    let bin = URL(fileURLWithPath: executable).resolvingSymlinksInPath().deletingLastPathComponent()
    let tool = [bin.appendingPathComponent("llvm-cov").path]
    let binary = "ViinoviServerTests.so"
  #endif
  let profile = directory.appendingPathComponent("default.profdata")
  let export = try run(
    tool + [
      "export", "-summary-only", "-instr-profile=\(profile.path)",
      products.appendingPathComponent(binary).path,
    ])
  guard export.status == 0 else { throw ReportError(description: "Could not export coverage") }
  return try JSONDecoder().decode(Coverage.self, from: export.output)
}

func reportCoverage() throws {
  let coverage = try loadCoverage()
  let prefix = URL(fileURLWithPath: "Sources").standardizedFileURL.path + "/"
  let targets = ["ViinoviCore", "ViinoviWorkflow", "ViinoviAdapters", "ViinoviServer"]
  var files: [String: Lines] = [:]
  for file in coverage.data.first?.files ?? [] where file.filename.hasPrefix(prefix) {
    let path = String(file.filename.dropFirst(prefix.count))
    guard targets.contains(where: { path.hasPrefix($0 + "/") }) else { continue }
    files[path] = file.summary.lines
  }

  for target in targets where !files.keys.contains(where: { $0.hasPrefix(target + "/") }) {
    throw ReportError(description: "Missing coverage for \(target)")
  }
  let total = files.values.reduce(0) { $0 + $1.count }
  let covered = files.values.reduce(0) { $0 + $1.covered }
  guard total > 0 else {
    throw ReportError(description: "No executable lines found in core, adapters or server")
  }

  let reports = URL(fileURLWithPath: ".build/reports", isDirectory: true)
  try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
  var json = try encoder.encode(Report(covered: covered, total: total, files: files))
  json.append(0x0a)
  try json.write(to: reports.appendingPathComponent("coverage.json"), options: .atomic)
  printScore("Line coverage", count: covered, total: total)
  guard covered * 100 >= total * 80 else {
    throw ReportError(description: "Line coverage must reach 80%")
  }
}

struct Violation: Decodable {
  let file: String
  let line: Int
  let reason: String
  let ruleId: String
}

func reportLint() throws {
  var files: Set<String> = [URL(fileURLWithPath: "Package.swift").standardizedFileURL.path]
  for directory in ["Sources", "Tests", "Scripts"] {
    for path in try FileManager.default.subpathsOfDirectory(atPath: directory)
    where path.hasSuffix(".swift") {
      files.insert(URL(fileURLWithPath: directory + "/" + path).standardizedFileURL.path)
    }
  }

  let result = try run(["swiftlint", "lint", "--strict", "--quiet", "--reporter", "json"])
  let decoder = JSONDecoder()
  decoder.keyDecodingStrategy = .convertFromSnakeCase
  let violations = try decoder.decode([Violation].self, from: result.output)
  let affected = violations.map { URL(fileURLWithPath: $0.file).standardizedFileURL.path }
  printScore("Lint-free files", count: files.subtracting(affected).count, total: files.count)
  for violation in violations {
    print("\(violation.file):\(violation.line): \(violation.reason) (\(violation.ruleId))")
  }
  guard result.status == 0, violations.isEmpty else {
    throw ReportError(description: "SwiftLint must report zero violations")
  }
}

do {
  switch Array(CommandLine.arguments.dropFirst()) {
  case []:
    try reportCoverage()
  case ["--score"]:
    try reportLint()
  default:
    throw ReportError(description: "Usage: swift Scripts/report.swift [--score]")
  }
} catch {
  FileHandle.standardError.write(Data("\(error)\n".utf8))
  exit(EXIT_FAILURE)
}
