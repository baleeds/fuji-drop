// swift-tools-version:6.0
import PackageDescription

// Runs spike check 5 (Apps/Spike/RAWProbe.swift, symlinked) on RAFs on the Mac.
// Core Image's RAW pipeline is the same as on iOS; timings and memory are not.
let package = Package(
    name: "rawprobe",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "../../Packages/LightsmithKit")],
    targets: [
        .executableTarget(name: "rawprobe", dependencies: [.product(name: "LightsmithKit", package: "LightsmithKit")],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
