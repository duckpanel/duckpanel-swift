// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "duckpanel-swift",
  platforms: [.iOS(.v15), .macOS(.v12), .tvOS(.v15), .watchOS(.v8), .visionOS(.v1)],
  products: [.library(name: "Duckpanel", targets: ["Duckpanel"])],
  targets: [
    .target(name: "ExceptionHook"),
    .target(
      name: "Duckpanel", dependencies: ["ExceptionHook"],
      resources: [.copy("PrivacyInfo.xcprivacy")]),
    .executableTarget(name: "DuckpanelConformanceAdapter", dependencies: ["Duckpanel"]),
    .testTarget(name: "DuckpanelTests", dependencies: ["Duckpanel"], resources: [.copy("Fixtures")]),
  ],
  swiftLanguageModes: [.v6]
)
