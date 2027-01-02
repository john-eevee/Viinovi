import Foundation
import PklSwift
import ViinoviCore

extension WorkflowDefinition {
  private static let packageURI =
    "package://github.com/viinovi/workflow/releases/download/workflow-v0.1.0/workflow@0.1.0"
  package static let schemaURI =
    packageURI
    + "::sha256:397377a2faec9d24979d742f3501361d3c57e3d213ecb29eeebe85b8053b016b#/Workflow.pkl"
  private static let metadataURL = "https://" + packageURI.dropFirst("package://".count)
  private static let schema = NSRegularExpression.escapedPattern(for: schemaURI) + "$"

  package static func load(
    path: String, cacheDir: String? = nil, root: String? = nil
  ) async throws -> Self {
    configurePklExecutable()
    let cacheDir = cacheDir ?? EvaluatorOptions.cacheDir
    do {
      return try await evaluate(path: path, cacheDir: cacheDir, root: root)
    } catch let error as PklError {
      let deniedDownload =
        error.message.contains("Refusing to read resource `\(metadataURL)`")
        || error.message.contains("Refusing to read resource `\(metadataURL).zip`")
      guard deniedDownload else { throw error }
      // Pkl 0.33 checks resource permissions on cache misses. Only the fixed schema
      // runs in this evaluator. Retry the user's workflow with resources disabled.
      try await cacheSchema(in: cacheDir)
      return try await evaluate(path: path, cacheDir: cacheDir, root: root)
    }
  }

  private static func cacheSchema(in cacheDir: String) async throws {
    guard let source = ModuleSource.uri(schemaURI) else { throw ValidationError.invalidMetadata }
    let resources = [metadataURL, metadataURL + ".zip"].map {
      NSRegularExpression.escapedPattern(for: $0) + "$"
    }
    // GitHub redirects both files to signed URLs under viinovi/workflow's repository ID.
    let redirects =
      "https://release-assets.githubusercontent.com/github-production-release-asset/1520139019/"
    let options = EvaluatorOptions(
      // Pkl evaluates the fixed expression below through its synthetic repl:text module.
      allowedModules: [schema, "repl:text$"],
      allowedResources: resources + [NSRegularExpression.escapedPattern(for: redirects)],
      timeout: .seconds(5),
      cacheDir: cacheDir)
    try await withEvaluator(options: options) { evaluator in
      _ = try await evaluator.evaluateExpression(source: source, expression: "1", as: Int.self)
    }
  }

  private static func evaluate(path: String, cacheDir: String, root: String?) async throws -> Self {
    let options = EvaluatorOptions(
      allowedModules: ["file:", "pkl:", schema], allowedResources: [],
      env: root == nil ? nil : [:], properties: root == nil ? nil : [:],
      timeout: .seconds(5), rootDir: root, cacheDir: cacheDir)
    let definition = try await withEvaluator(options: options) { evaluator in
      try await evaluator.evaluateModule(source: .path(path), as: Self.self)
    }
    try definition.validate()
    return definition
  }
}
