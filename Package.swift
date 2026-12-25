// swift-tools-version:6.0
import PackageDescription

let package = Package(
  name: "Kopumi",
  platforms: [.macOS("26.0"), .iOS("26.0")],
  // The iPhone app (../KopumiIOS) uses KopumiCore from here by local path.
  products: [.library(name: "KopumiCore", targets: ["KopumiCore"])],
  targets: [
    .target(name: "KopumiCore"),
    .executableTarget(name: "Kopumi", dependencies: ["KopumiCore"]),
  ]
)
