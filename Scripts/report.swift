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

func reportCoverage() throws {
  let result = try run(["swift", "test", "--force-resolved-versions", "--show-codecov-path"])
  guard result.status == 0,
    let path = String(bytes: result.output, encoding: .utf8)?.trimmingCharacters(in: .newlines),
    !path.isEmpty
  else {
    throw ReportError(description: "Could not locate the SwiftPM coverage report")
  }

  let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
  let coverage = try JSONDecoder().decode(Coverage.self, from: data)
  let prefix = URL(fileURLWithPath: "Sources/Viinovi").standardizedFileURL.path + "/"
  var files: [String: Lines] = [:]
  for file in coverage.data.first?.files ?? [] where file.filename.hasPrefix(prefix) {
    files[String(file.filename.dropFirst(prefix.count))] = file.summary.lines
  }

  let total = files.values.reduce(0) { $0 + $1.count }
  let covered = files.values.reduce(0) { $0 + $1.covered }
  guard total > 0 else {
    throw ReportError(description: "No executable lines found in Sources/Viinovi")
  }

  let directory = URL(fileURLWithPath: ".build/reports", isDirectory: true)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
  var json = try encoder.encode(Report(covered: covered, total: total, files: files))
  json.append(0x0a)
  try json.write(to: directory.appendingPathComponent("coverage.json"), options: .atomic)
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
