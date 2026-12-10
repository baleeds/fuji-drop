// swift-tools-version:6.0
import PackageDescription

// Remove-tool probe: the app's masks (FujiDropKit) and Vision's instances on a RAF, then a
// MI-GAN fill composited at full resolution. See ../README.md.
let package = Package(
    name: "removeprobe",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "../../../Packages/FujiDropKit")],
    targets: [
        .executableTarget(name: "removeprobe", dependencies: [.product(name: "FujiDropKit", package: "FujiDropKit")],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
