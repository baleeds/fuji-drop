import Darwin
import Foundation

/// The steps from launch to the Library showing, each timed from the process's start: what the
/// blank screen at launch waits on. The app sets `log` (the iPhone: its render log). Any thread.
public enum LaunchTimeline {
    nonisolated(unsafe) public static var log: (@Sendable (String) -> Void)?

    /// When the process started, from the kernel (before any of Lightsmith's code ran).
    public static let processStart: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return Date() }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }()

    /// Logs `step` with the seconds since the process started, and whether it's on the main thread.
    public static func mark(_ step: String) {
        guard let log else { return }
        let seconds = Date().timeIntervalSince(processStart)
        log("launch \(String(format: "%.3f", seconds)) s\(Thread.isMainThread ? " (main)" : ""): \(step)")
    }
}
