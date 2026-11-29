// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FujiDropKit",
    platforms: [.iOS(.v26), .macOS(.v15)],
    products: [
        .library(name: "FujiDropKit", targets: ["FujiDropKit"]),
    ],
    targets: [
        .target(
            name: "FujiDropKit",
            // Copied as-is and compiled on first use (MLModel.compileModel), so it works the
            // same under `swift test` and in the app.
            resources: [.copy("Resources/SceneMasksModel.mlpackage")]
        ),
        .testTarget(
            name: "FujiDropKitTests",
            dependencies: ["FujiDropKit"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v5]
)
