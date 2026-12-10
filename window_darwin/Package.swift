// swift-tools-version:5.10
import Foundation
import PackageDescription

// Verification can use a staged SDK distribution before its release tag exists.
let sdk: Package.Dependency = if let staged = ProcessInfo.processInfo.environment["EXT_DARWIN_SDK"], !staged.isEmpty {
    .package(name: "ext", path: staged)
} else {
    .package(url: "https://github.com/webong/ext.git", revision: "ext-macos-0.5.0")
}

let package = Package(
    name: "ExtWindowDarwin",
    platforms: [.macOS(.v12)],
    dependencies: [sdk],
    targets: [
        .executableTarget(name: "ExtWindowDarwin", dependencies: [
            .product(name: "ExtPluginGuest", package: "ext"),
            .product(name: "ExtSystem", package: "ext"),
        ]),
        .testTarget(name: "ExtWindowDarwinTests", dependencies: ["ExtWindowDarwin"]),
    ]
)
