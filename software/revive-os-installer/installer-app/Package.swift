// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ReviveInstaller",
    platforms: [.macOS(.v10_15)],
    targets: [
        .executableTarget(name: "ReviveInstaller", path: "Sources/ReviveInstaller")
    ]
)
