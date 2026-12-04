import CoreGraphics
import Foundation
import os

/// A log of the editor's preview renders, for the intermittent black frames (docs/render-spike.md,
/// "Black frames"): each render's quality (interactive while a drag is on), stock, time, the picture's mean brightness and
/// the memory the app had left, plus when drags (sliders, colour wheels) begin and end, and the owner's reports (the editor's
/// ⋯ menu, Report Black Frame). In the app's Documents, `render.log`; pull it with
/// `xcrun devicectl device copy from --domain-type appDataContainer --domain-identifier
/// <bundle id> --source Documents/render.log --destination .`
///
/// Capped on disk: past `maxBytes` the log becomes `render.old.log` (replacing the one before)
/// and starts again, so it never holds more than twice that. Each report also keeps its own copy
/// of the renders before it (`report`), so a report is never rolled over. Nothing is kept in
/// memory but the open file and at most a few pictures waiting to be measured. All of it runs
/// on the log's own queue, never the render's or the main thread.
enum RenderLog {
    static let maxBytes: UInt64 = 1_000_000

    /// Appends `line`, stamped with the time and the memory the app has left. Any thread; the
    /// file work happens on the log's own queue, never the caller's.
    static func write(_ line: String) {
        let stamped = stamp(line)
        queue.async { append(stamped) }
    }

    /// Logs a preview render: `line`, then the picture's mean brightness (`mean`) and how long
    /// measuring it took. Measured on the log's queue, after the frame has gone to the screen's
    /// queue, so the render isn't held up. A backlog (measuring slower than the renders come)
    /// skips the measuring rather than holding pictures.
    static func render(_ line: String, image: CGImage?) {
        let stamped = stamp(line)
        let skip = backlog.withLock { pending -> Bool in
            guard pending < maxPending else { return true }
            pending += 1
            return false
        }
        queue.async {
            var text = stamped
            if let image, !skip {
                let clock = ContinuousClock()
                var value: Double?
                let took = clock.measure { value = mean(image) }
                text += value.map { String(format: " mean=%.3f", $0) } ?? " mean=error"
                text += String(format: " (%.1f ms)", Double(took.components.attoseconds) / 1e15 + Double(took.components.seconds) * 1000)
            } else {
                text += image == nil ? " mean=none" : " mean=skipped"
            }
            if !skip { backlog.withLock { $0 -= 1 } }
            append(text)
        }
    }

    /// The renders a report keeps: the log's last 128 KB, about a thousand lines (a minute or
    /// more of dragging).
    static let reportBytes = 128 * 1024
    /// Reports kept; past this the oldest goes.
    static let maxReports = 30

    /// The owner saw a black frame just now: marked in the log with `details`, and the log up
    /// to the mark copied to its own file in `Black Frame Reports`, which the log's cap never
    /// rolls over (at most `maxReports` of them, about 4 MB). On the log's queue, after every
    /// line logged before it.
    static func report(_ details: String) {
        let mark = stamp("REPORTED: black frame seen; \(details)")
        let name = fileStampFormatter.string(from: Date()) + ".log"
        queue.async {
            append(mark)
            try? handle?.synchronize()
            let fm = FileManager.default
            try? fm.createDirectory(at: reportsURL, withIntermediateDirectories: true)
            try? tail(reportBytes).write(to: reportsURL.appendingPathComponent(name))
            let reports = ((try? fm.contentsOfDirectory(at: reportsURL, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "log" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for old in reports.dropLast(maxReports) { try? fm.removeItem(at: old) }
        }
    }

    /// The picture's mean brightness, 0…1, from a 16 × 16 draw (alpha ignored): a black frame
    /// reads 0. Nil if it couldn't be drawn.
    static func mean(_ image: CGImage) -> Double? {
        var px = [UInt8](repeating: 0, count: 16 * 16 * 4)
        let drawn = px.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            return true
        }
        guard drawn else { return nil }
        var sum = 0
        for i in stride(from: 0, to: px.count, by: 4) { sum += Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]) }
        return Double(sum) / Double(16 * 16 * 3 * 255)
    }

    // MARK: File (on `queue` only)

    private static let queue = DispatchQueue(label: "RenderLog", qos: .utility)
    /// Renders waiting to be measured, and the most allowed.
    private static let backlog = OSAllocatedUnfairLock(initialState: 0)
    private static let maxPending = 4
    nonisolated(unsafe) private static var handle: FileHandle?

    private static let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private static let url = directory.appendingPathComponent("render.log")
    private static let oldURL = directory.appendingPathComponent("render.old.log")
    private static let reportsURL = directory.appendingPathComponent("Black Frame Reports", isDirectory: true)

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    /// Report file names: UTC to the millisecond, so they sort in order and never collide.
    private static let fileStampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH-mm-ss.SSS'Z'"
        return f
    }()

    /// `line` with the time and the memory the app has left now (when it happened, not when
    /// it's written).
    private static func stamp(_ line: String) -> String {
        "\(stampFormatter.string(from: Date())) avail=\(os_proc_available_memory() / 1_048_576)MB \(line)"
    }

    /// Appends a line, reopening the log if it was deleted (e.g. in the Files app) and rolling
    /// it over past `maxBytes`.
    private static func append(_ line: String) {
        let fm = FileManager.default
        if handle != nil, !fm.fileExists(atPath: url.path) {
            try? handle?.close()
            handle = nil
        }
        if handle == nil { handle = open() }
        guard let h = handle else { return }
        if (try? h.offset()) ?? 0 >= maxBytes {
            try? h.close()
            handle = nil
            try? fm.removeItem(at: oldURL)
            do {
                try fm.moveItem(at: url, to: oldURL)
            } catch {
                // Couldn't keep it as the old log: start again rather than outgrow the cap.
                try? Data().write(to: url)
            }
            handle = open()
        }
        try? handle?.write(contentsOf: Data((line + "\n").utf8))
    }

    /// The log's last `count` bytes, from the old log too when the current one is shorter,
    /// starting at a whole line.
    private static func tail(_ count: Int) -> Data {
        let current = (try? Data(contentsOf: url)) ?? Data()
        var data = current.suffix(count)
        if data.count < count, let older = try? Data(contentsOf: oldURL) {
            data = older.suffix(count - data.count) + data
        }
        if data.count == count, let newline = data.firstIndex(of: UInt8(ascii: "\n")) {
            data = data[data.index(after: newline)...]
        }
        return Data(data)
    }

    /// The log open for appending, at its end.
    private static func open() -> FileHandle? {
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let h = try? FileHandle(forWritingTo: url)
        _ = try? h?.seekToEnd()
        return h
    }
}
