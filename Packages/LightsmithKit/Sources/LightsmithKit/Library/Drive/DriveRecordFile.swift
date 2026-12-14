import Foundation

/// One photo's file in `Records/`: its item and all its variants. Each record is kept as a
/// JSON string holding its exact bytes, so a newer app's record survives a round trip byte
/// for byte, and top-level fields this app doesn't know are kept when it rewrites the file.
///
/// ```json
/// { "format": 1, "key": "DSCF1234.RAF-35012345",
///   "item": "{\n  \"key\" : …}", "variants": { "7F3A…": "{…}" } }
/// ```
struct DriveRecordFile {
    static let currentFormat = 1
    static let mimeType = "application/json"

    private(set) var raw: [String: Any]

    init(key: String) {
        raw = ["format": Self.currentFormat, "key": key, "variants": [String: String]()]
    }

    init(data: Data) throws {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DriveError.malformed("record file isn't a JSON object")
        }
        raw = object
    }

    init(object: [String: Any]) { raw = object }

    var format: Int { (raw["format"] as? NSNumber)?.intValue ?? Self.currentFormat }
    /// Written by a newer app in a shape this one can't safely rewrite.
    var isReadOnly: Bool { format > Self.currentFormat }
    var key: String? { raw["key"] as? String }

    var itemData: Data? { (raw["item"] as? String).map { Data($0.utf8) } }

    var variants: [UUID: Data] {
        var out: [UUID: Data] = [:]
        for (id, text) in raw["variants"] as? [String: String] ?? [:] {
            if let uuid = UUID(uuidString: id) { out[uuid] = Data(text.utf8) }
        }
        return out
    }

    func record(_ name: RecordName) -> Data? {
        switch name {
        case .item: return itemData
        case .variant(let id): return (raw["variants"] as? [String: String])?[id.uuidString].map { Data($0.utf8) }
        }
    }

    mutating func set(_ data: Data, for name: RecordName) {
        let text = String(decoding: data, as: UTF8.self)
        switch name {
        case .item:
            raw["item"] = text
        case .variant(let id):
            var variants = raw["variants"] as? [String: String] ?? [:]
            variants[id.uuidString] = text
            raw["variants"] = variants
        }
    }

    func encoded() throws -> Data {
        try JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
    }

    /// The photo as the library reads it; nil without a readable item.
    func stored(previewTag: String?) -> StoredPhoto? {
        guard let itemData, let item = try? LibraryCoding.decoder().decode(LibraryPhotoItem.self, from: itemData) else { return nil }
        return StoredPhoto(item: item, itemData: itemData, variants: variants, previewTag: previewTag)
    }

    /// Several files for one photo (two devices made one each before either saw the other's):
    /// one file holding the item and variants the library's merge rules pick.
    static func merged(_ files: [DriveRecordFile]) -> DriveRecordFile {
        var result = files[0]
        let decoder = LibraryCoding.decoder()
        let items = files.compactMap { f -> (item: LibraryPhotoItem, data: Data)? in
            guard let data = f.itemData, let item = try? decoder.decode(LibraryPhotoItem.self, from: data) else { return nil }
            return (item, data)
        }
        if !items.isEmpty { result.set(LibraryMerge.pickItem(items).data, for: .item) }
        var groups: [UUID: [LibraryMerge.Candidate]] = [:]
        var unreadable: [UUID: Data] = [:]
        for file in files {
            for (id, data) in file.variants {
                if let variant = try? decoder.decode(Variant.self, from: data) {
                    groups[id, default: []].append(LibraryMerge.Candidate(variant: variant, data: data))
                } else if unreadable[id] == nil {
                    unreadable[id] = data
                }
            }
        }
        for (id, data) in unreadable where groups[id] == nil { result.set(data, for: .variant(id)) }
        for (id, group) in groups { result.set(LibraryMerge.merge(group).data, for: .variant(id)) }
        return result
    }
}
