// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "UOttawaVPN",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "VPNCore"),
        .executableTarget(name: "UOttawaVPN", dependencies: ["VPNCore"]),
        .testTarget(name: "VPNCoreTests", dependencies: ["VPNCore"]),
    ]
)
