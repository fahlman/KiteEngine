// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "KiteEngine",
    platforms: [.macOS("27.2.1")],
    products: [
        .library(name: "KiteEngine", targets: ["KiteEngine"]),
    ],
    targets: [
        .target(name: "KiteEngine"),
        // Test-only: the lock test runs it as a second process. It isn't a product.
        .executableTarget(name: "KiteEngineTestLockHolder"),
        .testTarget(name: "KiteEngineTests", dependencies: ["KiteEngine"]),
    ],
    swiftLanguageModes: [.v6]
)
