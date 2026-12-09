import Foundation

/// Developer › Export Edits for Auto: the owner's edits as ground truth for Auto
/// (`docs/AUTO-PLAN.md`), from the Keepers library (`LibrarySession.exportEdits`) and from
/// Photos (`PhotoEditor.exportEdits`) into one folder. Each edit is its original and, beside it,
/// `<name>.json` (the edit's `EditSettings`).
public struct EditExport: Sendable {
    public var exported = 0
    public var otherStock = 0
    public var notEdited = 0
    /// Photos edits from before the film engine: they open on Standard, but weren't made on it.
    public var older = 0
    public var failed: [String] = []
    /// File names used so far, so a second photo with the same name doesn't overwrite the first.
    var names = Set<String>()

    public init() {}

    /// `stem`, or `stem-2`, `stem-3`… when it's taken.
    mutating func claim(_ stem: String) -> String {
        var name = stem, n = 1
        while names.contains(name.lowercased()) {
            n += 1
            name = "\(stem)-\(n)"
        }
        names.insert(name.lowercased())
        return name
    }
}

extension LibrarySession {
    /// Writes each keeper's edit into `directory`: the main variant's when it's on `stock` (nil:
    /// any) and changes something Auto sets, else the most recently changed variant that does.
    /// Originals in Google Drive are downloaded. JPEG keepers are skipped (Auto reads RAWs).
    public func exportEdits(stock: String?, into directory: URL, adding start: EditExport = EditExport(),
                            progress: @escaping @Sendable (Int, Int) -> Void) async -> EditExport {
        var result = start
        guard let library else { return result }
        let items = await library.items.filter { $0.original.kind != .jpeg }
        for (i, item) in items.enumerated() {
            progress(i, items.count)
            let edited = await library.variants(of: item.key)
                .filter { !$0.isReadOnly && AutoAdjust.Values($0.settings) != AutoAdjust.Values() }
            guard !edited.isEmpty else {
                result.notEdited += 1
                continue
            }
            let main = await library.mainVariant(of: item.key)?.id
            let onStock = edited.filter { stock == nil || $0.settings.stock == stock }
            guard let variant = onStock.first(where: { $0.id == main }) ?? onStock.max(by: { $0.modified.date < $1.modified.date }) else {
                result.otherStock += 1
                continue
            }
            do {
                let original = try await originalFile(for: item.key)
                let stem = result.claim(item.name)
                let ext = (item.original.fileName as NSString).pathExtension
                try FileManager.default.copyItem(at: original, to: directory.appendingPathComponent("\(stem).\(ext)"))
                try variant.settings.encoded().write(to: directory.appendingPathComponent("\(stem).json"))
                result.exported += 1
            } catch {
                result.failed.append("\(item.name): \(error.localizedDescription)")
            }
        }
        progress(items.count, items.count)
        return result
    }
}
