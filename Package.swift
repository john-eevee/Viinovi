// swift-tools-version: 6.4
import PackageDescription

let package = Package(
  name: "viinovi",
  platforms: [.macOS(.v15)],
  products: [
    .executable(name: "viinovi-server", targets: ["ViinoviServer"]),
    .executable(name: "viinovi-cli", targets: ["ViinoviCLI"]),
  ],
  dependencies: [
    .package(url: "https://github.com/vapor/jwt-kit.git", from: "5.9.2"),
    .package(url: "https://github.com/swift-server/swift-service-lifecycle", from: "2.13.0"),
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.106.1"),
    .package(url: "https://github.com/soto-project/soto-core.git", from: "7.18.0"),
    .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.37.1"),
    .package(url: "https://github.com/apple/swift-crypto.git", from: "5.4.0"),
    .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1"),
    .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.29.0"),
    .package(url: "https://github.com/apple/pkl-swift.git", from: "0.11.0"),
    .package(url: "https://github.com/apple/swift-configuration.git", from: "1.6.0"),
    .package(url: "https://github.com/apple/swift-log.git", from: "1.18.0"),
    .package(url: "https://github.com/x-sheep/swift-property-based.git", from: "2.1.0"),
  ],
  targets: [
    .systemLibrary(
      name: "StructuralFingerprint",
      path: "Vendored/structural-fingerprint/include"
    ),
    .target(name: "ViinoviCore"),
    .target(
      name: "ViinoviWorkflow",
      dependencies: ["ViinoviCore", .product(name: "PklSwift", package: "pkl-swift")]
    ),
    .target(
      name: "ViinoviAdapters",
      dependencies: [
        "ViinoviCore",
        "ViinoviWorkflow",
        "StructuralFingerprint",
        .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOHTTP1", package: "swift-nio"),
        .product(name: "_NIOFileSystem", package: "swift-nio"),
        .product(name: "SotoSignerV4", package: "soto-core"),
        .product(name: "AsyncHTTPClient", package: "async-http-client"),
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      linkerSettings: [
        .unsafeFlags(["-L", ".build/rust/debug"], .when(configuration: .debug)),
        .unsafeFlags(["-L", ".build/rust/release"], .when(configuration: .release)),
      ]
    ),
    .executableTarget(
      name: "ViinoviServer",
      dependencies: [
        .product(name: "JWTKit", package: "jwt-kit"),
        "ViinoviCore",
        "ViinoviAdapters",
        "ViinoviWorkflow",
        .product(name: "AsyncHTTPClient", package: "async-http-client"),
        .product(name: "Hummingbird", package: "hummingbird"),
        .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
        .product(name: "Configuration", package: "swift-configuration"),
        .product(name: "PklSwift", package: "pkl-swift"),
        .product(name: "Logging", package: "swift-log"),
      ]
    ),
    .executableTarget(name: "ViinoviCLI", dependencies: ["ViinoviCore", "ViinoviWorkflow"]),
    .testTarget(name: "ViinoviCoreTests", dependencies: ["ViinoviCore"]),
    .testTarget(
      name: "ViinoviServerTests",
      dependencies: [
        .product(name: "JWTKit", package: "jwt-kit"),
        "ViinoviCore",
        "ViinoviAdapters",
        "ViinoviServer",
        "ViinoviWorkflow",
        .product(name: "AsyncHTTPClient", package: "async-http-client"),
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "GRDB", package: "GRDB.swift"),
        .product(name: "HummingbirdTesting", package: "hummingbird"),
        .product(name: "PropertyBased", package: "swift-property-based"),
      ]
    ),
  ]
)
