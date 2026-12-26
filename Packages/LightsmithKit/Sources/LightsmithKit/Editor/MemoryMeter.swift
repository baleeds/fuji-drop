import Darwin
import Foundation
#if os(iOS)
import os
#endif

/// The process's memory while something runs (docs/MASKS-PLAN.md M3, export memory): its
/// footprint at the start and at its peak, and on iOS the least memory the app had left before
/// the system would end it (`os_proc_available_memory`). Sampled every 5 ms on its own thread,
/// so it measures the whole process, whatever queue does the work. `start()`, then `stop()`.
public final class MemoryMeter: @unchecked Sendable {
    public struct Reading: Sendable, CustomStringConvertible {
        public var startFootprint: Int
        public var peakFootprint: Int
        /// Nil off iOS.
        public var leastAvailable: Int?
        public var seconds: Double

        public var description: String {
            let mb = MemoryMeter.mb
            var text = "footprint \(mb(startFootprint)) → peak \(mb(peakFootprint)) (+\(mb(peakFootprint - startFootprint)))"
            if let leastAvailable { text += ", least left \(mb(leastAvailable))" }
            return text + String(format: ", %.1f s", seconds)
        }
    }

    private let lock = NSLock()
    private var reading: Reading
    private var running = true
    private let finished = DispatchSemaphore(value: 0)
    /// Signalled by `stop`, so the sampler ends without finishing its 5 ms wait.
    private let wake = DispatchSemaphore(value: 0)
    private let started = Date()

    private init() {
        reading = Reading(startFootprint: Self.footprint(), peakFootprint: 0, leastAvailable: Self.available(), seconds: 0)
        reading.peakFootprint = reading.startFootprint
    }

    /// Starts sampling.
    public static func start() -> MemoryMeter {
        let meter = MemoryMeter()
        let thread = Thread { [meter] in
            while meter.sample() { _ = meter.wake.wait(timeout: .now() + .milliseconds(5)) }
            meter.finished.signal()
        }
        thread.qualityOfService = .userInitiated
        thread.start()
        return meter
    }

    /// Stops sampling: what it saw.
    public func stop() -> Reading {
        _ = sample()
        lock.withLock { running = false }
        wake.signal()
        finished.wait()
        return lock.withLock {
            reading.seconds = Date().timeIntervalSince(started)
            return reading
        }
    }

    /// One sample; false once stopped.
    private func sample() -> Bool {
        let footprint = Self.footprint(), available = Self.available()
        return lock.withLock {
            reading.peakFootprint = max(reading.peakFootprint, footprint)
            if let available { reading.leastAvailable = min(reading.leastAvailable ?? available, available) }
            return running
        }
    }

    /// `bytes` in whole megabytes ("12 MB").
    public static func mb(_ bytes: Int) -> String { String(format: "%.0f MB", Double(bytes) / 1_048_576) }

    /// The process's physical footprint (what the system counts against it).
    public static func footprint() -> Int { vmInfo().map { Int($0.phys_footprint) } ?? 0 }

    /// The highest `footprint` the process has reached.
    public static func peakFootprint() -> Int { vmInfo().map { Int($0.ledger_phys_footprint_peak) } ?? 0 }

    private static func vmInfo() -> task_vm_info_data_t? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info : nil
    }

    /// The memory the app has left before the system would end it; nil off iOS.
    static func available() -> Int? {
        #if os(iOS)
        return Int(os_proc_available_memory())
        #else
        return nil
        #endif
    }
}
