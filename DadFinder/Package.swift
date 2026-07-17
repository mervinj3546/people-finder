// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "DadFinder",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "DadFinder",
            path: "Sources/DadFinder",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
