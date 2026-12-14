// swift-tools-version:6.0
import PackageDescription

// Remove step 1 (docs/REMOVE-PLAN.md): filling the decoded light, not the finished picture.
// Writes a RAF's scene-linear decode, renders a patched decode the rest of the way, and moves a
// patch to other exposure and white balance as the editor does. See ../README.md.
let package = Package(
    name: "earlyprobe",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "../../../Packages/LightsmithKit")],
    targets: [
        .executableTarget(name: "earlyprobe", dependencies: [.product(name: "LightsmithKit", package: "LightsmithKit")],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
