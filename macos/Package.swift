// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MaxMusic",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "MaxMusic", targets: ["MaxMusic"])],
    targets: [
        .executableTarget(
            name: "MaxMusic", path: "Sources",
            swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))]
        )
    ]
)
