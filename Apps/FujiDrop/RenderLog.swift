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
/// and starts again, so it never holds more than twice that. Nothing is kept in memory but the
/// open file.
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

    /// The owner saw a black frame just now.
    static func report() { write("REPORTED: black frame seen") }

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

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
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
