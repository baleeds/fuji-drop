import CoreML
import CoreVideo
import SwiftUI
import Darwin

/// Times Depth Anything V2 Small's Core ML variants on this phone: per variant and compute unit,
/// the load, the first prediction and the median of 20, and the app's memory (physical footprint)
/// after loading. Writes Documents/depth-bench.txt as well as showing it.
@main
struct DepthBenchApp: App {
    @State private var log = "Running…\n"

    var body: some Scene {
        WindowGroup {
            ScrollView { Text(log).font(.system(.footnote, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).padding() }
                .task { await run() }
        }
    }

    @MainActor private func add(_ line: String) {
        log += line + "\n"
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("depth-bench.txt")
        try? log.write(to: url, atomically: true, encoding: .utf8)
    }

    private func run() async {
        await add("footprint at start: \(Self.footprint()) MB")
        let units: [(String, MLComputeUnits)] = [("ANE", .cpuAndNeuralEngine), ("GPU", .cpuAndGPU), ("CPU", .cpuOnly)]
        for variant in ["F16", "F16P6", "F16INT8"] {
            guard let url = Bundle.main.url(forResource: "DepthAnythingV2Small\(variant)", withExtension: "mlmodelc") else {
                await add("\(variant): not in the bundle"); continue
            }
            for (name, unit) in units {
                let line = await Task.detached { Self.time(url, unit) }.value
                await add("\(variant) \(name): \(line)")
            }
        }
        await add("done")
    }

    nonisolated static func time(_ url: URL, _ unit: MLComputeUnits) -> String {
        do {
            let config = MLModelConfiguration()
            config.computeUnits = unit
            let before = footprint()
            let t0 = Date()
            let model = try MLModel(contentsOf: url, configuration: config)
            let load = Date().timeIntervalSince(t0)
            let input = try MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: picture())])
            let t1 = Date()
            _ = try model.prediction(from: input)
            let first = Date().timeIntervalSince(t1)
            var times: [Double] = []
            for _ in 0..<20 {
                let t = Date()
                _ = try model.prediction(from: input)
                times.append(Date().timeIntervalSince(t))
            }
            times.sort()
            let after = footprint()
            return String(format: "load %.0f ms, first %.0f ms, median %.1f ms, max %.1f ms; footprint %d → %d MB",
                          load * 1000, first * 1000, times[10] * 1000, times[19] * 1000, before, after)
        } catch {
            return "failed: \(error)"
        }
    }

    /// A 518 × 392 picture with something in it (gradients and a disc), BGRA.
    nonisolated static func picture() -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 518, 392, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let b = buffer!
        CVPixelBufferLockBaseAddress(b, [])
        let row = CVPixelBufferGetBytesPerRow(b)
        let p = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<392 {
            for x in 0..<518 {
                let inDisc = (x - 300) * (x - 300) + (y - 220) * (y - 220) < 90 * 90
                let i = y * row + x * 4
                p[i] = UInt8(inDisc ? 200 : x * 255 / 518)
                p[i + 1] = UInt8(inDisc ? 120 : y * 255 / 392)
                p[i + 2] = UInt8(inDisc ? 60 : 128)
                p[i + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(b, [])
        return b
    }

    /// The app's physical footprint, MB (what iOS counts against its limit).
    nonisolated static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return r == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }
}
