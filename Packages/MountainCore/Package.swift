// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "MountainCore",
  platforms: [.macOS("26.0")],
  products: [
    .library(name: "MountainCore", targets: ["MountainCore"]),
    .executable(name: "mountain-verify", targets: ["MountainVerify"]),
  ],
  dependencies: [
    .package(url: "https://github.com/RuiNelson/SwiftSMB.git", exact: "5.3.0")
  ],
  targets: [
    .target(
      name: "MountainCore",
      dependencies: [
        .product(name: "SwiftSMB", package: "SwiftSMB")
      ]),
    .executableTarget(name: "MountainVerify", dependencies: ["MountainCore"]),
    .testTarget(name: "MountainCoreTests", dependencies: ["MountainCore"]),
  ]
)
