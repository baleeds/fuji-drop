// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LightsmithKit",
    platforms: [.iOS(.v26), .macOS(.v15)],
    products: [
        .library(name: "LightsmithKit", targets: ["LightsmithKit"]),
    ],
    dependencies: [
        // SQLite for the library's database (docs/LIBRARY-INDEX-PLAN.md; MIT).
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        // LibRaw 0.22.2, vendored unchanged and used under CDDL 1.0 (see CLibRaw/VENDORED.md).
        // Only its C API is exposed. Always optimised: unoptimised Markesteijn is very slow, and
        // Debug builds on the phone would make every merge painful. No OpenMP (Apple's clang
        // doesn't ship it); the merge does its own strip parallelism.
        .target(
            name: "CLibRaw",
            exclude: ["VENDORED.md", "LICENSE.CDDL", "COPYRIGHT"],
            publicHeadersPath: "libraw",
            cxxSettings: [
                .headerSearchPath("."),
                .define("USE_ZLIB"),
                .unsafeFlags(["-O3", "-w"]),
            ],
            linkerSettings: [.linkedLibrary("z")]
        ),
        .target(
            name: "LightsmithKit",
            dependencies: ["CLibRaw", .product(name: "GRDB", package: "GRDB.swift")],
            // Core ML models: scene masks (tools/scene-segmentation), face landmarks, blendshapes
            // and hair (tools/face-models), the light classifier (tools/scene-light). Xcode compiles them at build time; `swift test`
            // copies them and BundledModel compiles them on first use. Film stocks
            // (tools/film-stocks; CC BY-SA 4.0, licence and changelog alongside).
            resources: [
                .copy("Resources/SceneMasksModel.mlpackage"),
                .copy("Resources/FaceLandmarks.mlpackage"),
                .copy("Resources/FaceBlendshapes.mlpackage"),
                .copy("Resources/HairSegmenter.mlpackage"),
                .copy("Resources/FaceAccessories.mlpackage"),
                .copy("Resources/SceneLight.mlpackage"),
                .copy("Resources/SubjectMatte.mlpackage"),
                .copy("Resources/LaMa512.mlpackage"),
                // Depth Anything V2 Small (tools/depth; Apache-2.0, licence alongside).
                .copy("Resources/DepthAnything.mlpackage"),
                .copy("Resources/Stocks"),
                // Core Image kernels compiled at build time (tools/build-kernels.sh, MetalKernels).
                .copy("Resources/Kernels"),
                .copy("Resources/EFFICIENTVIT_LICENSE.txt"),
                .copy("Resources/LAMA_LICENSE.txt"),
                .copy("Resources/DEPTH_ANYTHING_LICENSE.txt"),
                // Lensfun's vignetting (tools/lensfun-export.py; CC BY-SA 3.0, licence alongside).
                .copy("Resources/LensShading.json"),
                .copy("Resources/LENSFUN_LICENSE.txt"),
            ]
        ),
        .testTarget(
            name: "LightsmithKitTests",
            // CLibRaw: raw sensor values as the reference for decode tests (RawTiles).
            dependencies: ["LightsmithKit", "CLibRaw"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v5],
    cxxLanguageStandard: .cxx17
)
