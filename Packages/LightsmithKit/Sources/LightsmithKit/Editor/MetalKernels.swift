import CoreImage
import CryptoKit
import Foundation

/// Core Image colour kernels, by name, from Metal source.
///
/// Each kernel is used from a library of its own: Core Image keys the programs it builds (a kernel
/// fused with the transforms before it) by the library, so two kernels of one library could be run
/// in each other's place.
///
/// The libraries are compiled when the app is built (`tools/build-kernels.sh`, into
/// `Resources/Kernels/<platform>/<key>.<kernel>.metallib`, the key a hash of the source), since
/// compiling at run time costs about half a second per kernel on the iPhone (docs/MASKS-PLAN.md,
/// M4b measurement 1). A source with no libraries for it (changed since the script ran, or the
/// simulator) is compiled here, as before; `KernelLibraryTests` fails until the script is run again.
enum MetalKernels {
    static func colorKernels(_ source: String, label: String) -> [String: CIColorKernel] {
        if let built = precompiled(source) { return built }
        StockLibrary.log.info("\(label, privacy: .public) kernels not precompiled: compiling at run time")
        return compiled(source, label: label)
    }

    /// General kernels (ones that sample, `coreimage::sampler`), by name, as `colorKernels`.
    static func generalKernels(_ source: String, label: String) -> [String: CIKernel] {
        if let built = precompiledGeneral(source) { return built }
        StockLibrary.log.info("\(label, privacy: .public) kernels not precompiled: compiling at run time")
        do {
            var out: [String: CIKernel] = [:]
            for kernel in try CIKernel.kernels(withMetalString: source) { out[kernel.name] = kernel }
            return out
        } catch {
            StockLibrary.log.error("\(label, privacy: .public) kernels didn't compile: \(String(describing: error), privacy: .public)")
            return [:]
        }
    }

    /// Every general kernel of `source` from its precompiled library; nil unless all are there.
    static func precompiledGeneral(_ source: String) -> [String: CIKernel]? {
        var out: [String: CIKernel] = [:]
        for name in names(in: source) {
            guard let url = libraryURL(source, kernel: name), let data = try? Data(contentsOf: url),
                  let kernel = try? CIKernel(functionName: name, fromMetalLibraryData: data)
            else { return nil }
            out[name] = kernel
        }
        return out.isEmpty ? nil : out
    }

    /// Every kernel source in the app, for `tools/build-kernels.sh` and `KernelLibraryTests`.
    static var allSources: [(label: String, source: String)] {
        [("Guided mask", GuidedMask.Kernels.source), ("Guided matte", GuidedMatte.Kernels.source),
         ("Edge blend", EdgeBlend.source), ("Window mask", WindowMask.source),
         ("Film light", FilmLight.source), ("Color tools", ColorTools.source), ("Soften", ColorSoften.source),
         ("Detail", EditRenderer.DetailBands.source), ("Dehaze", EditRenderer.dehazeSource),
         ("Scene model input", SceneModelInput.logLumaSource), ("Lens blur", LensBlur.source),
         ("Sharpening map", SharpeningMap.source), ("LibRaw detail", LibRawBacking.source),
         ("Color studio", ColorStudio.source), ("Tone curves", ToneCurves.source),
         ("Lens distortion", LensDistortion.source), ("Smart contrast", AreaTone.source)]
    }

    /// The source's kernel names, in order: its `[[stitchable]]` functions.
    static func names(in source: String) -> [String] {
        let pattern = try! NSRegularExpression(pattern: #"\[\[\s*stitchable\s*\]\]\s+[\w:]+\s+(\w+)\s*\("#)
        return pattern.matches(in: source, range: NSRange(source.startIndex..., in: source)).compactMap {
            Range($0.range(at: 1), in: source).map { String(source[$0]) }
        }
    }

    /// The source's key: the start of its SHA-256, hex.
    static func key(_ source: String) -> String {
        SHA256.hash(data: Data(source.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The folder of this platform's precompiled libraries; nil where there are none (the simulator).
    static var platformFolder: String? {
        #if targetEnvironment(simulator)
        return nil
        #elseif os(iOS)
        return "Kernels/ios"
        #else
        return "Kernels/macos"
        #endif
    }

    /// The URL of one kernel's precompiled library, if it's in the bundle.
    static func libraryURL(_ source: String, kernel: String, folder: String? = platformFolder) -> URL? {
        guard let folder else { return nil }
        return Bundle.module.url(forResource: "\(key(source)).\(kernel)", withExtension: "metallib", subdirectory: folder)
    }

    /// Every precompiled library in `folder`.
    static func libraries(in folder: String) -> [URL] {
        Bundle.module.urls(forResourcesWithExtension: "metallib", subdirectory: folder) ?? []
    }

    /// Every kernel of `source` from its precompiled library; nil unless all of them are there.
    static func precompiled(_ source: String) -> [String: CIColorKernel]? {
        var out: [String: CIColorKernel] = [:]
        for name in names(in: source) {
            guard let url = libraryURL(source, kernel: name), let data = try? Data(contentsOf: url),
                  let kernel = try? CIColorKernel(functionName: name, fromMetalLibraryData: data)
            else { return nil }
            out[name] = kernel
        }
        return out.isEmpty ? nil : out
    }

    /// Every kernel of `source` compiled now. The first comes from the first compile; each other
    /// from a compile of its own.
    static func compiled(_ source: String, label: String) -> [String: CIColorKernel] {
        do {
            let all = try CIKernel.kernels(withMetalString: source).compactMap { $0 as? CIColorKernel }
            var out: [String: CIColorKernel] = [:]
            for (i, kernel) in all.enumerated() {
                out[kernel.name] = i == 0 ? kernel
                    : try CIKernel.kernels(withMetalString: source + "\n// \(label) \(kernel.name)\n")
                        .first { $0.name == kernel.name } as? CIColorKernel
            }
            return out
        } catch {
            StockLibrary.log.error("\(label, privacy: .public) kernels didn't compile: \(String(describing: error), privacy: .public)")
            return [:]
        }
    }
}
