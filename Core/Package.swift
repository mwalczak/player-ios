// swift-tools-version:5.9
import PackageDescription

// Everything that isn't UI or video: usable (and tested) on macOS and Linux alike.
let package = Package(
    name: "BunnyCore",
    platforms: [.iOS(.v17), .tvOS(.v17), .macOS(.v14)],
    products: [.library(name: "BunnyCore", targets: ["BunnyCore"])],
    dependencies: [
        // CryptoKit for Linux, where the tests also run; Apple platforms use the system one.
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
    ],
    targets: [
        .target(
            name: "BunnyCore",
            dependencies: [.product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))]
        ),
        .testTarget(name: "BunnyCoreTests", dependencies: ["BunnyCore"]),
    ]
)
