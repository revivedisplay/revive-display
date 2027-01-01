// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ReviveOSMenu",
    platforms: [.macOS(.v10_15)],
    targets: [
        .executableTarget(name: "ReviveOSMenu", path: "Sources/ReviveOSMenu")
    ]
)
