// swift-tools-version: 6.2

import PackageDescription

let package = Package(
  name: "DirBuffCLI",
  platforms: [
    .macOS(.v14)
  ],
  products: [
    .library(
      name: "DirBuffCLICore",
      targets: ["DirBuffCLICore"]
    ),
    .library(
      name: "DirBuffCLIService",
      targets: ["DirBuffCLIService"]
    ),
    .executable(
      name: "dirbuff",
      targets: ["dirbuff"]
    ),
  ],
  dependencies: [
    .package(path: "../core"),
    .package(path: "../kit"),
    .package(path: "../ui"),
  ],
  targets: [
    .target(
      name: "DirBuffCLICore",
      dependencies: [
        .product(name: "DirBuffCore", package: "core")
      ]
    ),
    .target(
      name: "DirBuffCLIService",
      dependencies: [
        "DirBuffCLICore",
        .product(name: "DirBuffCore", package: "core"),
        .product(name: "DirBuffKit", package: "kit"),
        .product(name: "DirBuffUI", package: "ui"),
      ]
    ),
    .executableTarget(
      name: "dirbuff",
      dependencies: ["DirBuffCLICore"]
    ),
    .testTarget(
      name: "DirBuffCLITests",
      dependencies: [
        "DirBuffCLICore",
        "DirBuffCLIService",
        .product(name: "DirBuffCore", package: "core"),
        .product(name: "DirBuffKit", package: "kit"),
        .product(name: "DirBuffUI", package: "ui"),
      ]
    ),
  ],
  swiftLanguageModes: [.v6]
)
