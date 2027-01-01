import Foundation

let project = "Config/workflow"
let repository = "repos/viinovi/workflow"
let files = FileManager.default

struct PackageError: Error, CustomStringConvertible {
  let description: String
}

func require(_ condition: Bool, _ message: String) throws {
  guard condition else { throw PackageError(description: message) }
}

func run(_ arguments: [String], cache: URL? = nil) throws -> Data {
  let process = Process()
  let pipe = Pipe()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
  process.arguments = arguments
  process.standardOutput = pipe
  if let cache {
    var environment = ProcessInfo.processInfo.environment
    environment["VIINOVI_WORKFLOW_CACHE"] = cache.path
    process.environment = environment
  }
  try process.run()
  let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
  process.waitUntilExit()
  if process.terminationStatus != 0 {
    FileHandle.standardError.write(output)
    throw PackageError(
      description: "\(arguments[0]) failed with status \(process.terminationStatus)")
  }
  return output
}

func text(_ arguments: [String]) throws -> String {
  guard let output = String(bytes: try run(arguments), encoding: .utf8) else {
    throw PackageError(description: "Expected UTF-8 output from \(arguments[0])")
  }
  return output.trimmingCharacters(in: .newlines)
}

func digest(_ asset: URL) throws -> String {
  #if os(macOS)
    let checksum = try text(["shasum", "-a", "256", asset.path])
  #else
    let checksum = try text(["sha256sum", asset.path])
  #endif
  guard let hash = checksum.split(separator: " ").first, hash.count == 64 else {
    throw PackageError(description: "Invalid SHA-256 output for \(asset.lastPathComponent)")
  }
  let sidecar = try String(contentsOf: asset.appendingPathExtension("sha256"), encoding: .utf8)
  try require(
    hash == sidecar.trimmingCharacters(in: .whitespacesAndNewlines),
    "Invalid checksum for \(asset.lastPathComponent)")
  return String(hash)
}

struct Metadata: Decodable {
  let name: String
  let version: String
  let packageUri: String
  let packageZipUrl: String
  let packageZipChecksums: [String: String]
  let dependencies: [String: String]
}

func verifyAssets(_ directory: URL, version: String) throws -> String {
  let name = "workflow@\(version)"
  let metadata = directory.appendingPathComponent(name)
  let archive = metadata.appendingPathExtension("zip")
  let expected = [name, name + ".sha256", name + ".zip", name + ".zip.sha256"]
  try require(
    try files.contentsOfDirectory(atPath: directory.path).sorted() == expected,
    "Unexpected package assets")

  let metadataHash = try digest(metadata)
  let archiveHash = try digest(archive)
  let data = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: metadata))
  let base = "github.com/viinovi/workflow/releases/download/workflow-v\(version)/\(name)"
  let uri = "package://\(base)"
  try require(data.name == "workflow" && data.version == version, "Wrong package version")
  try require(data.packageUri == uri, "Wrong package URI")
  try require(data.packageZipUrl == "https://\(base).zip", "Wrong ZIP URL")
  try require(data.packageZipChecksums["sha256"] == archiveHash, "Wrong ZIP checksum")
  try require(data.dependencies.isEmpty, "Unexpected package dependencies")
  try require(
    try run(["unzip", "-Z1", archive.path]) == Data("Workflow.pkl\n".utf8),
    "Unexpected ZIP entries")
  let source = try Data(contentsOf: URL(fileURLWithPath: "\(project)/Workflow.pkl"))
  try require(
    try run(["unzip", "-p", archive.path, "Workflow.pkl"]) == source,
    "Packaged schema differs from source")
  return "amends \"\(uri)::sha256:\(metadataHash)#/Workflow.pkl\""
}

func checkExample(_ reference: String, directory: URL, published: Bool) throws {
  let local = "Examples/workflow.pkl"
  let example = directory.appendingPathComponent("workflow.pkl")
  let contents = try String(contentsOfFile: local, encoding: .utf8)
  let lines = contents.split(separator: "\n", maxSplits: 1)
  try require(
    lines.count == 2 && lines[0] == "amends \"../Config/workflow/Workflow.pkl\"",
    "Unexpected example schema")
  try (reference + "\n" + lines[1]).write(to: example, atomically: true, encoding: .utf8)

  let expected = try run(["pkl", "eval", "--no-project", "-f", "json", local])
  let cli = try text(["swift", "build", "--show-bin-path"]) + "/viinovi-cli"
  // The published checks start with independent empty caches, then reuse each cache.
  let cache = directory.appendingPathComponent("cache")
  let cliCache = published ? directory.appendingPathComponent("cli-cache") : cache
  for _ in 0..<(published ? 2 : 1) {
    let actual = try run([
      "pkl", "eval", "--no-project", "--cache-dir", cache.path, "-f", "json", example.path,
    ])
    try require(actual == expected, "Packaged workflow differs from local workflow")
    let result = try run([cli, "validate", example.path], cache: cliCache)
    try require(result == Data("ok\n".utf8), "CLI validation failed")
  }
}

struct Destination: Decodable {
  let visibility: String
  let permissions: [String: Bool]
  let defaultBranch: String
}

struct Reference: Decodable {
  let ref: String
}

struct Commit: Decodable {
  let sha: String
}

struct Release: Decodable {
  struct Asset: Decodable {
    let id: Int
    let name: String
    let state: String
  }

  let id: Int
  let tagName: String
  let draft: Bool
  let body: String?
  let assets: [Asset]
}

func github<T: Decodable>(_ endpoint: String, _ arguments: [String] = []) throws -> T {
  let decoder = JSONDecoder()
  decoder.keyDecodingStrategy = .convertFromSnakeCase
  return try decoder.decode(T.self, from: run(["gh", "api", endpoint] + arguments))
}

func createDraft(tag: String, notes: String) throws -> Release {
  try require(
    ProcessInfo.processInfo.environment["GH_TOKEN"]?.isEmpty == false,
    "Missing cross-repository publishing token")
  let destination: Destination = try github(repository)
  try require(
    destination.visibility == "public" && destination.permissions["push"] == true,
    "Expected a public repository with write access")
  let refs: [Reference] = try github("\(repository)/git/matching-refs/tags/\(tag)")
  try require(!refs.contains { $0.ref == "refs/tags/\(tag)" }, "Tag already exists")
  let pages: [[Release]] = try github("\(repository)/releases", ["--paginate", "--slurp"])
  try require(!pages.joined().contains { $0.tagName == tag }, "Release or draft already exists")
  let head: Commit = try github("\(repository)/commits/\(destination.defaultBranch)")
  return try github(
    "\(repository)/releases",
    [
      "--method", "POST", "-f", "tag_name=\(tag)", "-f", "target_commitish=\(head.sha)",
      "-f", "name=\(tag)", "-f", "body=\(notes)", "-F", "draft=true",
    ])
}

func publish(tag: String, directory: URL, reference: String) throws {
  let notes = "```pkl\n\(reference)\n```"
  let draft = try createDraft(tag: tag, notes: notes)
  let endpoint = "\(repository)/releases/\(draft.id)"
  print("Verifying draft \(draft.id)")
  let names = try files.contentsOfDirectory(atPath: directory.path).sorted()
  for name in names {
    let upload = "https://uploads.github.com/\(endpoint)/assets?name=\(name)"
    _ = try run([
      "gh", "api", upload, "--method", "POST", "--input",
      directory.appendingPathComponent(name).path,
      "-H", "Content-Type: application/octet-stream",
    ])
  }
  let uploaded: Release = try github(endpoint)
  try require(
    uploaded.draft && uploaded.tagName == tag && uploaded.body == notes,
    "Draft changed during upload")
  try require(uploaded.assets.map(\.name).sorted() == names, "Unexpected draft assets")
  for asset in uploaded.assets {
    let content = try run([
      "gh", "api", "\(repository)/releases/assets/\(asset.id)",
      "-H", "Accept: application/octet-stream",
    ])
    let original = try Data(contentsOf: directory.appendingPathComponent(asset.name))
    try require(
      asset.state == "uploaded" && content == original, "Draft asset mismatch: \(asset.name)")
  }
  let result: Release = try github(endpoint, ["--method", "PATCH", "-F", "draft=false"])
  try require(!result.draft && result.tagName == tag, "Publishing failed")
}

func main() throws {
  let args = Array(CommandLine.arguments.dropFirst())
  guard args.count == 2 || (args.count == 3 && ["--publish", "--published"].contains(args[2]))
  else {
    throw PackageError(
      description:
        "Usage: swift Scripts/workflow-package.swift <tag> <assets> [--publish|--published]")
  }
  let tag = args[0]
  let assets = URL(fileURLWithPath: args[1], isDirectory: true)
  let mode = args.count == 3 ? args[2] : ""
  try require(try text(["pkl", "--version"]).hasPrefix("Pkl 0.33.0 "), "Requires Pkl 0.33.0")
  let version = try text(["pkl", "eval", "-x", "package.version", "\(project)/PklProject"])
  try require(tag == "workflow-v" + version, "Tag does not match package version")

  let temporary = URL(fileURLWithPath: ".build", isDirectory: true).appendingPathComponent(
    UUID().uuidString)
  try files.createDirectory(at: temporary, withIntermediateDirectories: true)
  defer { try? files.removeItem(at: temporary) }
  if mode.isEmpty {
    try require(!files.fileExists(atPath: assets.path), "Use a fresh output directory")
    try files.createDirectory(at: assets, withIntermediateDirectories: true)
    _ = try run([
      "pkl", "project", "package", "--skip-publish-check", "--install",
      "--cache-dir", temporary.appendingPathComponent("cache").path, "--output-path", assets.path,
      project,
    ])
  }
  let reference = try verifyAssets(assets, version: version)
  print(reference)
  let guide = try String(contentsOfFile: "Docs/workflows.md", encoding: .utf8)
  try require(guide.contains(reference), "Update the documented pin")
  if mode == "--publish" {
    try publish(tag: tag, directory: assets, reference: reference)
  } else {
    try checkExample(reference, directory: temporary, published: mode == "--published")
  }
}

do {
  try main()
} catch {
  FileHandle.standardError.write(Data("\(error)\n".utf8))
  exit(EXIT_FAILURE)
}
