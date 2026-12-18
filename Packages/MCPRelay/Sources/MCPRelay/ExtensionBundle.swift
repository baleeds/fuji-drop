import Foundation

/// Lightsmith as a Claude Desktop extension (docs/CLAUDE-MCP-PLAN.md): an MCP Bundle (`.mcpb`,
/// manifest 0.3, github.com/modelcontextprotocol/mcpb), a zip of `manifest.json`, the bundled
/// helper as a `binary` server, and an icon. Opened with Claude Desktop it shows an Install
/// dialog; the helper finds Lightsmith's port and token through the app group, so the bundle
/// holds no secret and needs no settings.
public enum ExtensionBundle {
    public static let manifestVersion = "0.3"
    /// Where the helper sits in the bundle.
    public static let helperPath = "server/lightsmith-mcp"
    public static let iconPath = "icon.png"

    public struct Tool: Sendable, Equatable {
        public let name: String
        public let description: String
        public init(name: String, description: String) {
            self.name = name
            self.description = description
        }
    }

    /// The manifest, as JSON. `version` is made semver (1.0 → 1.0.0), which the format needs.
    public static func manifest(version: String, tools: [Tool], hasIcon: Bool) -> Data {
        var m: [String: Any] = [
            "manifest_version": manifestVersion,
            "name": "lightsmith",
            "display_name": "Lightsmith",
            "version": semver(version),
            "description": "See the photo open in Lightsmith's editor: its sliders, histogram and renders at any size.",
            "long_description": """
                Lets Claude read the photo open in Lightsmith's editor on this Mac: its film stock and sliders, \
                its histogram as numbers, and the picture or any part of it at the size Claude asks for. \
                Claude can suggest slider changes; it can't change the edit. Lightsmith must be open, with \
                Settings > Claude turned on.
                """,
            "author": ["name": "Lightsmith"],
            "server": [
                "type": "binary",
                "entry_point": helperPath,
                "mcp_config": ["command": "${__dirname}/\(helperPath)", "args": [String](), "env": [String: String]()],
            ],
            "tools": tools.map { ["name": $0.name, "description": $0.description] },
            "keywords": ["photo", "editor", "lightsmith", "film"],
            "compatibility": ["platforms": ["darwin"]],
        ]
        if hasIcon { m["icon"] = iconPath }
        return (try? JSONSerialization.data(withJSONObject: m, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    /// The whole bundle: the manifest, the helper (executable), and the icon if given.
    public static func make(version: String, tools: [Tool], helper: Data, icon: Data?) -> Data {
        var zip = ZipWriter()
        zip.add("manifest.json", manifest(version: version, tools: tools, hasIcon: icon != nil))
        zip.add(helperPath, helper, mode: 0o755)
        if let icon { zip.add(iconPath, icon) }
        return zip.finish()
    }

    static func semver(_ v: String) -> String {
        var parts = v.split(separator: ".").map { String(Int($0.prefix { $0.isNumber }) ?? 0) }
        while parts.count < 3 { parts.append("0") }
        return parts.prefix(3).joined(separator: ".")
    }
}

/// A zip archive of stored (uncompressed) files, each with its Unix permissions, so an
/// executable stays executable when unpacked. Dates are fixed, so the same files make the same
/// bytes. Enough for an extension bundle: no folders of their own, no Zip64 (under 4 GB).
public struct ZipWriter: Sendable {
    private var body = Data()
    private var central = Data()
    private var count: UInt16 = 0

    public init() {}

    public mutating func add(_ path: String, _ data: Data, mode: UInt16 = 0o644) {
        let name = Data(path.utf8)
        let crc = CRC32.checksum(data)
        let offset = UInt32(body.count)
        let (time, date): (UInt16, UInt16) = (0, (1 << 5) | 1)   // 1980-01-01 00:00

        var local = Data()
        local.le(UInt32(0x0403_4b50))
        local.le(UInt16(20))            // version needed
        local.le(UInt16(0x0800))        // flags: UTF-8 names
        local.le(UInt16(0))             // stored
        local.le(time); local.le(date)
        local.le(crc)
        local.le(UInt32(data.count)); local.le(UInt32(data.count))
        local.le(UInt16(name.count)); local.le(UInt16(0))
        body.append(local); body.append(name); body.append(data)

        var entry = Data()
        entry.le(UInt32(0x0201_4b50))
        entry.le(UInt16((3 << 8) | 20)) // made by Unix, so the external attributes are a mode
        entry.le(UInt16(20))
        entry.le(UInt16(0x0800))
        entry.le(UInt16(0))
        entry.le(time); entry.le(date)
        entry.le(crc)
        entry.le(UInt32(data.count)); entry.le(UInt32(data.count))
        entry.le(UInt16(name.count)); entry.le(UInt16(0)); entry.le(UInt16(0))   // name, extra, comment
        entry.le(UInt16(0)); entry.le(UInt16(0))                                 // disk, internal attributes
        entry.le(UInt32(0o100000 | UInt32(mode)) << 16)                          // regular file + mode
        entry.le(offset)
        central.append(entry); central.append(name)
        count += 1
    }

    public mutating func finish() -> Data {
        var end = Data()
        end.le(UInt32(0x0605_4b50))
        end.le(UInt16(0)); end.le(UInt16(0))
        end.le(count); end.le(count)
        end.le(UInt32(central.count)); end.le(UInt32(body.count))
        end.le(UInt16(0))
        return body + central + end
    }
}

/// CRC-32 (IEEE 802.3), as zip uses.
enum CRC32 {
    static let table: [UInt32] = (0..<256).map { i in
        (0..<8).reduce(UInt32(i)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    }

    static func checksum(_ data: Data) -> UInt32 {
        ~data.reduce(~UInt32(0)) { c, byte in table[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8) }
    }
}

extension Data {
    mutating func le<T: FixedWidthInteger>(_ v: T) {
        Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) }
    }
}
