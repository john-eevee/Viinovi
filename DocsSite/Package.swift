// swift-tools-version: 6.3
import PackageDescription

let extraSettings: [SwiftSetting] = [
  .enableExperimentalFeature("SuppressedAssociatedTypesWithDefaults"),
  .enableExperimentalFeature("LifetimeDependence"),
  .enableExperimentalFeature("Lifetimes"),
  .enableUpcomingFeature("LifetimeDependence"),
  .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
  .enableUpcomingFeature("InferIsolatedConformances"),
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("InternalImportsByDefault"),
]

let package = Package(
  name: "DocsSite",
  platforms: [.macOS(.v13)],
  dependencies: [
    .package(url: "https://github.com/brokenhandsio/kiln.git", from: "1.9.1")
  ],
  targets: [
    .executableTarget(
      name: "DocsSite",
      dependencies: [.product(name: "Kiln", package: "kiln")],
      swiftSettings: extraSettings
    )
  ]
)
