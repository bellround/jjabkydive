// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Jjabkydive",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(name: "Jjabkydive", swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)
