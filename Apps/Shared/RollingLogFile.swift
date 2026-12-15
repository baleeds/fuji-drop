import Foundation

/// A log file capped on disk, for the render logs (iPhone `RenderLog`, Mac `MacRenderLog`): past
/// `maxBytes` it becomes `<name>.old.log` (replacing the one before) and starts again, so it never
/// holds more than twice that. Reopened if it was deleted (e.g. in the Files app). Not
/// thread-safe: use it from its owner's queue only.
final class RollingLogFile: @unchecked Sendable {
    let url: URL
    let oldURL: URL
    let maxBytes: UInt64
    private let folder: URL
    private var handle: FileHandle?

    init(folder: URL, name: String, maxBytes: UInt64) {
        self.folder = folder
        url = folder.appendingPathComponent("\(name).log")
        oldURL = folder.appendingPathComponent("\(name).old.log")
        self.maxBytes = maxBytes
    }

    /// The time, as each line starts: `yyyy-MM-dd HH:mm:ss.SSS`. Any thread.
    static func stamp(_ date: Date = Date()) -> String { stampFormatter.string(from: date) }

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    /// Appends a line, rolling the log over past `maxBytes`.
    func append(_ line: String) {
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

    /// What's been written, on disk.
    func synchronize() { try? handle?.synchronize() }

    /// The whole log: the old part first, if it has rolled over.
    func contents() -> Data {
        synchronize()
        return ((try? Data(contentsOf: oldURL)) ?? Data()) + ((try? Data(contentsOf: url)) ?? Data())
    }

    /// The log's last `count` bytes, from the old log too when the current one is shorter,
    /// starting at a whole line.
    func tail(_ count: Int) -> Data {
        synchronize()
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
    private func open() -> FileHandle? {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        let h = try? FileHandle(forWritingTo: url)
        _ = try? h?.seekToEnd()
        return h
    }
}
