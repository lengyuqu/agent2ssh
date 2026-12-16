// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Agent2SSHNative",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Agent2SSHNative", targets: ["Agent2SSHNative"])],
    targets: [
        .binaryTarget(
            name: "GhosttyVt",
            url: "https://release.files.ghostty.org/libghostty-vt/1.1.0/ghostty-vt-1.1.0.xcframework.zip",
            checksum: "b5f38b438b152a9814ecb17b97b8303e61a56533613034f4486af4395def236a"
        ),
        .executableTarget(name: "Agent2SSHNative", dependencies: ["GhosttyVt"]),
        .testTarget(name: "Agent2SSHNativeTests", dependencies: ["Agent2SSHNative"])
    ]
)
