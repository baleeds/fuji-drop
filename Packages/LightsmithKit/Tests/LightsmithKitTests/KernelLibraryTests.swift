import CoreImage
@testable import LightsmithKit
import XCTest

/// Precompiled Core Image kernels (`MetalKernels`, `tools/build-kernels.sh`).
final class KernelLibraryTests: XCTestCase {
    /// Every kernel source has a library per kernel for macOS and iOS in the bundle, and they load.
    /// Fails after a kernel's source changes until `tools/build-kernels.sh` runs again.
    func testEveryKernelIsPrecompiled() throws {
        var missing: [String] = []
        for (label, source) in MetalKernels.allSources {
            let names = MetalKernels.names(in: source)
            XCTAssertFalse(names.isEmpty, "\(label): no [[stitchable]] kernels found")
            for name in names {
                for folder in ["Kernels/macos", "Kernels/ios"]
                where MetalKernels.libraryURL(source, kernel: name, folder: folder) == nil {
                    missing.append("\(folder) \(label) \(name)")
                }
            }
            XCTAssert(MetalKernels.precompiled(source) != nil || MetalKernels.precompiledGeneral(source) != nil,
                      "\(label): precompiled kernels don't load")
        }
        XCTAssert(missing.isEmpty, "Run tools/build-kernels.sh. Missing: \(missing.joined(separator: ", "))")
    }

    /// No library is left for a source that's gone (a changed kernel's old build).
    func testNoStaleLibraries() throws {
        let keys = Set(MetalKernels.allSources.map { MetalKernels.key($0.source) })
        for folder in ["Kernels/macos", "Kernels/ios"] {
            let urls = MetalKernels.libraries(in: folder)
            XCTAssertFalse(urls.isEmpty, "No libraries in \(folder)")
            let stale = urls.map(\.lastPathComponent).filter { !keys.contains(String($0.prefix { $0 != "." })) }
            XCTAssert(stale.isEmpty, "Run tools/build-kernels.sh. Stale in \(folder): \(stale)")
        }
    }

    /// A precompiled kernel gives what the same kernel compiled at run time gives.
    func testPrecompiledMatchesCompiled() throws {
        let source = SceneModelInput.logLumaSource
        let built = try XCTUnwrap(MetalKernels.precompiled(source)?["smiLogLuma"])
        let compiled = try XCTUnwrap(MetalKernels.compiled(source, label: "test")["smiLogLuma"])
        let image = CIImage(color: CIColor(red: 0.3, green: 0.5, blue: 0.7)).cropped(to: CGRect(x: 0, y: 0, width: 2, height: 2))
        func value(_ k: CIColorKernel) -> [Float] {
            EditRenderer.rgbaFloats(k.apply(extent: image.extent, arguments: [image])!, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                    colorSpace: nil)
        }
        XCTAssertEqual(value(built), value(compiled))
    }

    /// For `tools/build-kernels.sh`: writes each source as `<key>.metal` and its kernel names as
    /// `<key>.names` into LIGHTSMITH_KERNEL_DUMP.
    func testDumpSources() throws {
        guard let dir = ProcessInfo.processInfo.environment["LIGHTSMITH_KERNEL_DUMP"] else { throw XCTSkip("Set LIGHTSMITH_KERNEL_DUMP.") }
        let folder = URL(fileURLWithPath: dir)
        for (_, source) in MetalKernels.allSources {
            let key = MetalKernels.key(source)
            try source.write(to: folder.appendingPathComponent("\(key).metal"), atomically: true, encoding: .utf8)
            try MetalKernels.names(in: source).joined(separator: "\n")
                .write(to: folder.appendingPathComponent("\(key).names"), atomically: true, encoding: .utf8)
        }
    }
}
