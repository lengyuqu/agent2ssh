// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Agent2SSHNative",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Agent2SSHNative", targets: ["Agent2SSHNative"])],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.6")
    ],
    targets: [
        .executableTarget(name: "Agent2SSHNative", dependencies: ["SwiftTerm"]),
        .testTarget(name: "Agent2SSHNativeTests", dependencies: ["Agent2SSHNative"])
    ]
)
