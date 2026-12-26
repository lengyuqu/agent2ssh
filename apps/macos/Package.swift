// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Agent2SSHNative",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Agent2SSHNative", targets: ["Agent2SSHNative"]),
        .executable(name: "NativeInstaller", targets: ["NativeInstaller"]),
        .executable(name: "NativeUpdateFeed", targets: ["NativeUpdateFeed"])
    ],
    dependencies: [
        // YAML is the client-side editing format for playbooks (PM14). The daemon
        // only ever receives JSON, so this dependency stays inside the macOS
        // package: no Rust, Tauri or Windows code sees it. Yams is MIT-licensed
        // and pinned by Package.resolved.
        .package(url: "https://github.com/jpsim/Yams.git", exact: "5.4.0")
    ],
    targets: [
        .binaryTarget(
            name: "GhosttyVt",
            url: "https://release.files.ghostty.org/libghostty-vt/1.1.0/ghostty-vt-1.1.0.xcframework.zip",
            checksum: "b5f38b438b152a9814ecb17b97b8303e61a56533613034f4486af4395def236a"
        ),
        .target(name: "NativeUpdateKit"),
        .executableTarget(name: "NativeInstaller", dependencies: ["NativeUpdateKit"]),
        .executableTarget(name: "NativeUpdateFeed", dependencies: ["NativeUpdateKit"]),
        .executableTarget(
            name: "Agent2SSHNative",
            dependencies: ["GhosttyVt", "Yams", "NativeUpdateKit"],
            // Runtime appearance strings (PM26). Copied as lproj directories by
            // build-app.sh into Contents/Resources so the packaged app carries
            // the same tables as `swift test`.
            resources: [
                .copy("Resources/en.lproj"),
                .copy("Resources/zh-Hans.lproj")
            ]
        ),
        .testTarget(name: "Agent2SSHNativeTests", dependencies: ["Agent2SSHNative", "NativeUpdateKit"])
    ]
)
