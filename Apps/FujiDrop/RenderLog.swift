import CoreGraphics
import Foundation
import os

/// A log of the editor's preview renders, for the intermittent black frames (docs/render-spike.md,
/// "Black frames"): each render's quality, drag, stock, time, the picture's mean brightness and
/// the memory the app had left, plus when drags (sliders, colour wheels) begin and end, and the owner's reports (the editor's
/// ⋯ menu, Report Black Frame). In the app's Documents, `render.log`; pull it with
/// `xcrun devicectl device copy from --domain-type appDataContainer --domain-identifier
/// <bundle id> --source Documents/render.log --destination .`
///
/// Capped on disk: past `maxBytes` the log becomes `render.old.log` (replacing the one before)
/// and starts again, so it never holds more than twice that. Each report also keeps its own copy
/// of the renders before it (`report`), so a report is never rolled over. Nothing is kept in
/// memory but the open file.
enum RenderLog {
    static let maxBytes: UInt64 = 1_000_000

    /// Appends `line`, stamped with the time and the memory the app has left. Any thread.
    static func write(_ line: String) {
        let stamp = stampFormatter.string(from: Date())
        let available = os_proc_available_memory() / 1_048_576
        let data = Data("\(stamp) avail=\(available)MB \(line)\n".utf8)
        lock.withLock {
            if handle == nil { handle = open() }
            guard let h = handle else { return }
            if (try? h.offset()) ?? 0 >= maxBytes {
                try? h.close()
                let fm = FileManager.default
                try? fm.removeItem(at: oldURL)
                try? fm.moveItem(at: url, to: oldURL)
                handle = open()
            }
            try? handle?.write(contentsOf: data)
        }
    }

    /// The renders a report keeps: the log's last 128 KB, about a thousand lines (a minute or
    /// more of dragging).
    static let reportBytes = 128 * 1024
    /// Reports kept; past this the oldest goes.
    static let maxReports = 30

    /// The owner saw a black frame just now: marked in the log with `details`, and the log up
    /// to the mark copied to its own file in `Black Frame Reports`, which the log's cap never
    /// rolls over (at most `maxReports` of them, about 4 MB).
    static func report(_ details: String) {
        write("REPORTED: black frame seen; \(details)")
        lock.withLock {
            try? handle?.synchronize()
            let fm = FileManager.default
            try? fm.createDirectory(at: reportsURL, withIntermediateDirectories: true)
            let name = fileStampFormatter.string(from: Date()) + ".log"
            try? tail(reportBytes).write(to: reportsURL.appendingPathComponent(name))
            let reports = ((try? fm.contentsOfDirectory(at: reportsURL, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "log" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for old in reports.dropLast(maxReports) { try? fm.removeItem(at: old) }
        }
    }

    /// The log's last `count` bytes, from the old log too when the current one is shorter,
    /// starting at a whole line. Lock held.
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

    /// The picture's mean brightness, 0…1, from a 16 × 16 draw: a black frame reads 0.
    static func mean(_ image: CGImage) -> Double {
        var px = [UInt8](repeating: 0, count: 16 * 16 * 4)
        let drawn = px.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            return true
        }
        guard drawn else { return -1 }
        var sum = 0
        for i in stride(from: 0, to: px.count, by: 4) { sum += Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]) }
        return Double(sum) / Double(16 * 16 * 3 * 255)
    }

    // MARK: File

    private static let lock = NSLock()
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

    private static let fileStampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return f
    }()

    /// The log open for appending, at its end. Lock held.
    private static func open() -> FileHandle? {
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let h = try? FileHandle(forWritingTo: url)
        _ = try? h?.seekToEnd()
        return h
    }
}
