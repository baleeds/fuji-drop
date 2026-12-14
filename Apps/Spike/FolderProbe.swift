import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Spike 6: can a Files folder (Google Drive, iCloud Drive, On My iPhone) hold the Photos
/// library? See docs/KEEPERS-LIBRARY-PLAN.md, "Spikes before building" 1, 2 and 6. No camera
/// needed: originals are stood in for by 34 MB files of random bytes (random so the provider
/// can't compress or deduplicate them), and the Mac side of the two-device checks is
/// `tools/folder-probe/mac-probe.sh`.
///
/// Everything goes in a `LibraryPhotos Probe` subfolder of the picked folder, so it's easy to delete.
@MainActor
final class FolderProbe: ObservableObject {
    struct Line: Identifiable, Codable {
        var id = UUID()
        var date = Date()
        var text: String
    }

    /// One file in the probe folder, as the provider reports it.
    struct Item: Identifiable {
        var id: String { name }
        let name: String
        let size: Int64?
        let status: String
    }

    @Published private(set) var folderName: String?
    @Published private(set) var bookmarkNote = ""
    @Published private(set) var items: [Item] = []
    @Published private(set) var lines: [Line] = []
    @Published private(set) var busy = false
    @Published private(set) var watching = false

    private static let bookmarkKey = "folderProbe.bookmark"
    private static let sizeMB = 34
    private var root: URL?
    private var watchTask: Task<Void, Never>?
    private var sequence = 0

    private var probeFolder: URL? { root?.appendingPathComponent("Lightsmith Probe", isDirectory: true) }
    /// The shared "variant" both devices write: the conflict and latency check.
    private var sharedRecord: URL? {
        probeFolder?.appendingPathComponent("DSCF0001.keepers", isDirectory: true)
            .appendingPathComponent("variant-shared.json")
    }

    init() {
        lines = Self.savedLog()
        log("— Launch —")
        restoreBookmark()
    }

    // MARK: Folder and bookmark

    /// Restores the folder picked on an earlier launch: the "does the bookmark survive a
    /// relaunch / reboot" check.
    private func restoreBookmark() {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else {
            bookmarkNote = "No folder picked yet."
            return
        }
        var stale = false
        do {
            let url = try URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale)
            let access = url.startAccessingSecurityScopedResource()
            root = url
            folderName = url.lastPathComponent
            bookmarkNote = "Restored from bookmark at launch (stale \(stale), access \(access))."
            log("Bookmark restored at launch: \(url.path) stale=\(stale) access=\(access) [\(provider(of: url))]")
            if stale { saveBookmark(for: url) }
            refresh()
        } catch {
            bookmarkNote = "Bookmark failed to resolve: \(error.localizedDescription)"
            log("Bookmark failed to resolve at launch: \(error)")
        }
    }

    func picked(_ url: URL) {
        root?.stopAccessingSecurityScopedResource()
        let access = url.startAccessingSecurityScopedResource()
        root = url
        folderName = url.lastPathComponent
        saveBookmark(for: url)
        bookmarkNote = "Picked this launch. Quit the app (and try a reboot) to test the bookmark."
        log("Picked folder: \(url.path) access=\(access) [\(provider(of: url))]")
        refresh()
    }

    private func saveBookmark(for url: URL) {
        do {
            let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(data, forKey: Self.bookmarkKey)
        } catch {
            log("Saving bookmark failed: \(error)")
        }
    }

    /// A guess from the path, only to label the report.
    private func provider(of url: URL) -> String {
        let p = url.path
        if p.contains("Mobile Documents") { return "iCloud Drive" }
        if p.contains("File Provider Storage") || p.contains("/FileProvider/") { return "File Provider (e.g. Google Drive)" }
        if p.contains("/Containers/Shared/AppGroup/") { return "File Provider (app group)" }
        return "local / other"
    }

    // MARK: 1. Write a stand-in original

    /// Writes a 34 MB random file with a coordinated write, then watches its upload state.
    func writeOriginal() async {
        guard let folder = probeFolder else { return }
        busy = true; defer { busy = false }
        let name = "probe-\(Int(Date().timeIntervalSince1970)).RAF"
        let target = folder.appendingPathComponent(name)
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let mb = Self.sizeMB
        let made = await Task.detached { () -> String? in
            var bytes = [UInt8](repeating: 0, count: mb * 1_048_576)
            var rng = SystemRandomNumberGenerator()
            bytes.withUnsafeMutableBytes { raw in
                let words = raw.bindMemory(to: UInt64.self)
                for i in words.indices { words[i] = rng.next() }
            }
            do { try Data(bytes).write(to: staging); return nil } catch { return "\(error)" }
        }.value
        if let made { return log("Making the test file failed: \(made)") }

        let start = Date()
        let error = await Self.coordinatedCopy(from: staging, to: target, folder: folder)
        try? FileManager.default.removeItem(at: staging)
        if let error { return log("Write \(name) FAILED after \(ms(since: start)) ms: \(error)") }
        log("Wrote \(name) (\(mb) MB) in \(ms(since: start)) ms. Now: \(status(of: target))")
        refresh()
        Task { await trackUpload(target) }
    }

    /// Logs each change in a file's upload state for up to 15 minutes (while the app runs).
    private func trackUpload(_ url: URL) async {
        let start = Date()
        var last = ""
        while Date().timeIntervalSince(start) < 15 * 60, !Task.isCancelled {
            let now = status(of: url)
            if now != last {
                log("\(url.lastPathComponent) at +\(Int(Date().timeIntervalSince(start))) s: \(now)")
                last = now
            }
            if now.hasPrefix("local") || (now.contains("uploaded") && !now.contains("not uploaded")) { break }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    nonisolated private static func coordinatedCopy(from source: URL, to target: URL, folder: URL) async -> String? {
        await Task.detached {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch { return "create folder: \(error)" }
            var coordError: NSError?
            var copyError: String?
            NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing, error: &coordError) { url in
                do {
                    try? FileManager.default.removeItem(at: url)
                    try FileManager.default.copyItem(at: source, to: url)
                } catch { copyError = "\(error)" }
            }
            return coordError.map { "coordination: \($0)" } ?? copyError
        }.value
    }

    // MARK: 2. Read (downloads an original that isn't on the phone)

    func read(_ item: Item) async {
        guard let url = probeFolder?.appendingPathComponent(item.name) else { return }
        busy = true; defer { busy = false }
        let before = status(of: url)
        let start = Date()
        let result = await Task.detached { () -> Result<Int, Error> in
            var coordError: NSError?
            var result: Result<Int, Error> = .success(0)
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordError) { url in
                result = Result { try Data(contentsOf: url, options: .mappedIfSafe).count }
            }
            if let coordError { return .failure(coordError) }
            return result
        }.value
        switch result {
        case .success(let bytes):
            log("Read \(item.name): \(bytes / 1_048_576) MB in \(ms(since: start)) ms. Before: \(before). After: \(status(of: url))")
        case .failure(let error):
            log("Read \(item.name) FAILED after \(ms(since: start)) ms (before: \(before)): \(error)")
        }
        refresh()
    }

    /// iCloud Drive only: removes the local copy so the next read downloads it. On other
    /// providers the error is the finding.
    func evict(_ item: Item) {
        guard let url = probeFolder?.appendingPathComponent(item.name) else { return }
        do {
            try FileManager.default.evictUbiquitousItem(at: url)
            log("Evicted \(item.name). Now: \(status(of: url))")
        } catch {
            log("Evict \(item.name) failed: \(error.localizedDescription)")
        }
        refresh()
    }

    // MARK: 3. Two devices, one record

    /// Writes the shared record as this phone. Run `mac-probe.sh race` on the Mac at the same
    /// moment to provoke a conflict.
    func writeShared(times: Int) async {
        guard let url = sharedRecord else { return }
        busy = true; defer { busy = false }
        for _ in 0..<times {
            sequence += 1
            let json = #"{"device":"iphone","seq":\#(sequence),"written":\#(Date().timeIntervalSince1970)}"#
            let error = await Self.coordinatedWrite(Data(json.utf8), to: url)
            if let error { log("Shared write #\(sequence) failed: \(error)") }
            if times > 1 { try? await Task.sleep(for: .milliseconds(300)) }
        }
        log("Wrote the shared record \(times)× as iphone (last seq \(sequence)).")
        refresh()
    }

    nonisolated private static func coordinatedWrite(_ data: Data, to target: URL) async -> String? {
        await Task.detached {
            try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            var coordError: NSError?
            var writeError: String?
            NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing, error: &coordError) { url in
                do { try data.write(to: url, options: .atomic) } catch { writeError = "\(error)" }
            }
            return coordError.map { "coordination: \($0)" } ?? writeError
        }.value
    }

    /// Lists conflict copies (by name, as Drive and Dropbox make them) and iCloud's
    /// unresolved versions of the shared record.
    func scanConflicts() {
        guard let folder = probeFolder, let shared = sharedRecord else { return }
        let all = Self.listAll(folder)
        let copies = all.filter { name in
            let n = name.lowercased()
            return n.contains(" (") || n.contains("conflict") || n.contains("copy")
        }
        log("Conflict scan: \(copies.isEmpty ? "no copies by name" : copies.joined(separator: ", "))")
        if let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: shared), !versions.isEmpty {
            log("iCloud unresolved versions: " + versions.map {
                "\($0.localizedNameOfSavingComputer ?? "?") \($0.modificationDate?.formatted(date: .omitted, time: .standard) ?? "?")"
            }.joined(separator: ", "))
        } else {
            log("iCloud unresolved versions: none")
        }
        log("Shared record now reads: \(readShared() ?? "unreadable")")
    }

    private func readShared() -> String? {
        guard let url = sharedRecord else { return nil }
        var coordError: NSError?
        var text: String?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordError) { url in
            text = (try? Data(contentsOf: url)).flatMap { String(data: $0, encoding: .utf8) }
        }
        return text
    }

    // MARK: Watch

    /// Polls the probe folder every 2 s and logs what arrives or changes, with the delay since
    /// the other device wrote it: sync latency, record-before-original order, conflict copies.
    func toggleWatch() {
        if watching {
            watchTask?.cancel()
            watching = false
            log("Stopped watching.")
            return
        }
        guard let folder = probeFolder else { return }
        watching = true
        log("Watching \(folder.lastPathComponent) (keep the app open).")
        watchTask = Task { [weak self] in
            var seen: [String: String] = [:]
            var lastShared = ""
            var first = true
            while !Task.isCancelled {
                guard let self else { return }
                for name in Self.listAll(folder) {
                    let url = folder.appendingPathComponent(name)
                    let now = self.status(of: url)
                    if seen[name] != now {
                        if !first { self.log("Watch: \(name) → \(now)") }
                        seen[name] = now
                    }
                }
                if let shared = self.readShared(), shared != lastShared {
                    if !first { self.log("Watch: shared record changed: \(shared)\(Self.delay(in: shared))") }
                    lastShared = shared
                }
                first = false
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// "(+12.3 s after it was written)" when the record carries a write time.
    nonisolated private static func delay(in json: String) -> String {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let written = object["written"] as? Double else { return "" }
        return String(format: " (+%.1f s after it was written; clocks may differ slightly)",
                      Date().timeIntervalSince1970 - written)
    }

    // MARK: 6. Listing cost

    /// Makes `count` `.keepers` folders with two small JSON files each, like a real library.
    func makeScale(count: Int) async {
        guard let folder = probeFolder?.appendingPathComponent("Scale", isDirectory: true) else { return }
        busy = true; defer { busy = false }
        let start = Date()
        let failures = await Task.detached { () -> Int in
            var failures = 0
            let fm = FileManager.default
            for i in 0..<count {
                let item = folder.appendingPathComponent(String(format: "DSCF%04d.keepers", i), isDirectory: true)
                do {
                    try fm.createDirectory(at: item, withIntermediateDirectories: true)
                    try Data(#"{"key":"DSCF\#(i)","version":1}"#.utf8).write(to: item.appendingPathComponent("item.json"))
                    try Data(#"{"name":"Edit","exposure":0.3}"#.utf8).write(to: item.appendingPathComponent("variant-a.json"))
                } catch { failures += 1 }
            }
            return failures
        }.value
        log("Made \(count) .keepers folders in \(ms(since: start)) ms (\(failures) failed). Let them sync, then time the listing.")
    }

    /// Lists every `.keepers` folder and reads each file's date: what reconcile does at launch.
    func timeListing() async {
        guard let folder = probeFolder?.appendingPathComponent("Scale", isDirectory: true) else { return }
        busy = true; defer { busy = false }
        let start = Date()
        let (files, folders) = await Task.detached { () -> (Int, Int) in
            let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey]
            guard let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return (0, 0) }
            var files = 0, folders = 0
            for case let url as URL in e {
                let v = try? url.resourceValues(forKeys: Set(keys))
                if v?.isDirectory == true { folders += 1 } else { files += 1 }
            }
            return (files, folders)
        }.value
        log("Listed \(folders) folders / \(files) files with dates in \(ms(since: start)) ms.")
    }

    // MARK: Helpers

    func refresh() {
        guard let folder = probeFolder else { items = []; return }
        items = Self.listAll(folder)
            .filter { !$0.hasPrefix("Scale") }
            .map { name in
                let url = folder.appendingPathComponent(name)
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
                return Item(name: name, size: size, status: status(of: url))
            }
    }

    /// Paths relative to `folder`, skipping the Scale folder's contents. iCloud placeholders
    /// (".name.icloud") are listed under their real name.
    nonisolated private static func listAll(_ folder: URL) -> [String] {
        guard let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        let base = folder.standardizedFileURL.path + "/"
        var names: [String] = []
        for case let url as URL in e {
            var rel = url.standardizedFileURL.path.replacingOccurrences(of: base, with: "")
            if rel == "Scale" || rel.hasPrefix("Scale/") { e.skipDescendants(); continue }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { continue }
            let last = url.lastPathComponent
            if last.hasPrefix("."), last.hasSuffix(".icloud") {
                let real = String(last.dropFirst().dropLast(".icloud".count))
                rel = (rel as NSString).deletingLastPathComponent
                rel = rel.isEmpty ? real : rel + "/" + real
            }
            names.append(rel)
        }
        return names.sorted()
    }

    /// What the provider says about a file: downloaded, uploaded, errors.
    func status(of url: URL) -> String {
        let keys: Set<URLResourceKey> = [
            .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
            .ubiquitousItemIsUploadedKey, .ubiquitousItemIsUploadingKey, .ubiquitousItemUploadingErrorKey,
            .ubiquitousItemDownloadingErrorKey, .ubiquitousItemHasUnresolvedConflictsKey,
        ]
        guard let v = try? url.resourceValues(forKeys: keys) else {
            return FileManager.default.fileExists(atPath: url.path) ? "no resource values" : "missing"
        }
        guard v.isUbiquitousItem == true else { return "local (not ubiquitous)" }
        var parts: [String] = []
        switch v.ubiquitousItemDownloadingStatus {
        case .current?: parts.append("downloaded")
        case .downloaded?: parts.append("downloaded (older version)")
        case .notDownloaded?: parts.append("in cloud")
        default: parts.append("download status ?")
        }
        if v.ubiquitousItemIsDownloading == true { parts.append("downloading") }
        switch v.ubiquitousItemIsUploaded {
        case true?: parts.append("uploaded")
        case false?: parts.append(v.ubiquitousItemIsUploading == true ? "uploading" : "not uploaded")
        case nil: parts.append("upload status ?")
        }
        if v.ubiquitousItemHasUnresolvedConflicts == true { parts.append("CONFLICT") }
        if let e = v.ubiquitousItemUploadingError { parts.append("upload error: \(e.localizedDescription)") }
        if let e = v.ubiquitousItemDownloadingError { parts.append("download error: \(e.localizedDescription)") }
        return parts.joined(separator: ", ")
    }

    private func ms(since start: Date) -> Int { Int(Date().timeIntervalSince(start) * 1000) }

    private static let logKey = "folderProbe.log"

    /// Kept across launches (the last 300 lines), since the checks involve quitting and
    /// relaunching.
    private func log(_ text: String) {
        lines.append(Line(text: text))
        if lines.count > 300 { lines.removeFirst(lines.count - 300) }
        if let data = try? JSONEncoder().encode(lines) { UserDefaults.standard.set(data, forKey: Self.logKey) }
    }

    func clearLog() {
        lines = []
        UserDefaults.standard.removeObject(forKey: Self.logKey)
    }

    private static func savedLog() -> [Line] {
        guard let data = UserDefaults.standard.data(forKey: logKey),
              let lines = try? JSONDecoder().decode([Line].self, from: data) else { return [] }
        return lines
    }

    var hasFolder: Bool { root != nil }

    var report: String {
        var out = ["## Library folder (spike 6)", "Folder: \(folderName ?? "none") [\(root.map(provider(of:)) ?? "-")]",
                   "Bookmark: \(bookmarkNote)", "", "Files now:"]
        out += items.map { "- \($0.name) \($0.size.map { "\($0 / 1024) KB" } ?? "") · \($0.status)" }
        out.append("\nLog:")
        let fmt = Date.FormatStyle().month(.abbreviated).day().hour().minute().second()
        out += lines.map { "\($0.date.formatted(fmt))  \($0.text)" }
        return out.joined(separator: "\n")
    }
}

/// The section in the Spike app's list.
struct FolderProbeSection: View {
    @ObservedObject var probe: FolderProbe
    @State private var picking = false

    var body: some View {
        Section {
            LabeledContent("Folder", value: probe.folderName ?? "None")
            Text(probe.bookmarkNote).font(.caption).foregroundStyle(.secondary)
            Button(probe.hasFolder ? "Pick a different folder" : "Pick a folder…") { picking = true }
            if probe.hasFolder {
                Button("Write a 34 MB original") { Task { await probe.writeOriginal() } }
                Button("Write shared record (as iPhone)") { Task { await probe.writeShared(times: 1) } }
                Button("Write shared record 10× fast") { Task { await probe.writeShared(times: 10) } }
                Button("Scan for conflicts") { probe.scanConflicts() }
                Button(probe.watching ? "Stop watching" : "Watch for changes") { probe.toggleWatch() }
                Button("Refresh list") { probe.refresh() }
                ForEach(probe.items) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).font(.caption.monospaced())
                        Text("\(item.size.map { "\($0 / 1_048_576) MB · " } ?? "")\(item.status)")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .swipeActions {
                        Button("Read") { Task { await probe.read(item) } }.tint(.blue)
                        Button("Evict") { probe.evict(item) }.tint(.orange)
                    }
                }
                Button("Make 2,000 .keepers folders") { Task { await probe.makeScale(count: 2000) } }
                Button("Time listing them") { Task { await probe.timeListing() } }
            }
            ForEach(probe.lines.suffix(30).reversed()) { line in
                Text(line.text).font(.caption2.monospaced()).textSelection(.enabled)
            }
            if !probe.lines.isEmpty { Button("Clear log", role: .destructive) { probe.clearLog() } }
        } header: {
            Text("6. Library folder (no camera needed)")
        } footer: {
            Text("""
            Pick a folder in Google Drive or iCloud Drive (try both). Write an original, then leave \
            the app open and watch it upload; try again with the provider's app closed. From the \
            Mac, copy a real RAF into "Lightsmith Probe" and swipe → Read it here to time a download. \
            Two devices: run tools/folder-probe/mac-probe.sh on the Mac, Watch here. Airplane mode \
            and signed out are worth one try each. Quit and relaunch (and reboot once) to check \
            the folder comes back. Swipe a file for Read / Evict (Evict is iCloud only).
            """)
        }
        .disabled(probe.busy)
        .sheet(isPresented: $picking) {
            FolderPicker { probe.picked($0) }
        }
    }
}

/// The Files folder picker.
private struct FolderPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { onPick(url) }
        }
    }
}
