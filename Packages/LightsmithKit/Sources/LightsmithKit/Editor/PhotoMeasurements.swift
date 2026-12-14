import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A photo's auto masks and what was measured with them, saved with the photo
/// (docs/MASKS-PLAN.md M2), so the editor, export and every device render the same masks
/// without measuring. Measured once from the reference decode
/// (`ReferenceDecode`); a new model, system or reference decode never replaces them: only
/// Regenerate does (`generation` + 1).
///
/// Saved as files named by their content, written once: this record (JSON, `stored()`; a
/// photo with faces is a few hundred KB, mostly the face points) and each mask (`MaskFile`,
/// PNG). The photo's item holds only a `Ref` to the record, so the item stays small.
public struct PhotoMeasurements: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version = PhotoMeasurements.currentVersion
    /// 1 when first measured; + 1 per Regenerate.
    public var generation: Int
    /// When measured, and on which device (`DeviceID`), to settle two devices measuring at once.
    public var made: Date
    public var device: String
    /// What was measured, its masks' planes left out (`masks` names their files). Its key says
    /// with which system, models and reference decode: provenance, never a reason to measure again.
    public var measured: EditMasks.Snapshot
    /// Each mask's file, by kind (as `EditMasks.Snapshot.planes`).
    public var masks: [String: MaskFile]
    /// Each mask group's version (`MaskRegion.maskGroup`: People, the Subject, a scene group),
    /// which layers name (`AutoMaskRef`): 1 when first measured (absent), + 1 per Regenerate of it.
    public var versions: [String: Int] = [:]
    /// A group's version before its last Regenerate, so undoing it renders as before: one per
    /// group, until the group is regenerated again.
    public var earlier: [String: Earlier] = [:]
    /// Whether its current scene masks are baked (`EditMasks.baked`, files "baked.scene.<group>",
    /// and the bright areas' "matted.scene.<group>" and the Subject's "matted.subject";
    /// docs/MASKS-PLAN.md M4). False for records from before M4, until baked (`baking`).
    public var baked = false
    /// The bake that made its baked and matted files (`EditMasks.bakeVersion`); nil from M4a (1).
    /// A record from an earlier bake reads as the current bake's with the files that bake changed
    /// left out (`init(from:)`), so it's baked again where needed and saved again.
    public var bakeVersion: Int?

    /// Which bake it's baked by: 0 for not baked.
    var bake: Int { Self.bake(baked: baked, version: bakeVersion) }
    static func bake(baked: Bool, version: Int?) -> Int { baked ? version ?? 1 : 0 }

    /// Whether it's baked by the current bake.
    public var isBaked: Bool { bake >= EditMasks.bakeVersion }

    /// The regions found (`EditMasks.regions`), from the record alone: none of its mask files
    /// are read. As measured now (an edit kept on an earlier version after a Regenerate may
    /// differ).
    public var regions: Set<MaskRegion> {
        let scene = foundScene
        return Set(MaskRegion.allCases.filter { $0.found(people: measured.people != nil, subject: measured.subject != nil, scene: scene) })
    }

    /// Whether faces were found (`EditMasks.hasFaces`), from the record alone.
    public var hasFaces: Bool { !(measured.faces?.faces.isEmpty ?? true) }

    /// Whether a scene group was found (`SceneMask.has`), from the record's shares.
    private var foundScene: (SceneGroup) -> Bool {
        guard let scene = measured.scene else { return { _ in false } }
        func groups(_ d: [String: Double]) -> [SceneGroup: Double] {
            Dictionary(uniqueKeysWithValues: d.compactMap { k, v in SceneGroup(rawValue: k).map { ($0, v) } })
        }
        let coverage = groups(scene.coverage), confident = groups(scene.confident)
        return { SceneMask.found($0, coverage: coverage, confident: confident) }
    }

    /// Whether every found scene group (`SceneMask.has`) has its baked file, every found bright
    /// area Edge blend refines in the photo's light its matted one, and a found Subject its matted one.
    var madeAll: Bool {
        typealias S = EditMasks.Snapshot
        if masks[S.baked(S.depth)] == nil { return false }
        if measured.subject != nil {
            if masks[S.matted(S.subject)] == nil || (measured.people != nil && masks[S.matted(S.person)] == nil) { return false }
        }
        guard measured.scene != nil else { return true }
        let found = foundScene, classes = measured.sceneClasses
        return MaskRegion.allCases.allSatisfy { region in
            guard let g = region.sceneGroup, found(g) else { return true }
            let kind = S.scene(g.rawValue)
            return masks[S.baked(kind)] != nil && (EdgeBlend.settings(region, classes: classes) == nil || masks[S.matted(kind)] != nil)
        }
    }

    /// A group's earlier version: its values (`measured`, that group's only) and mask files.
    public struct Earlier: Codable, Sendable, Equatable {
        public var version: Int
        public var measured: EditMasks.Snapshot
        public var masks: [String: MaskFile]
    }

    public init(version: Int = PhotoMeasurements.currentVersion, generation: Int, made: Date, device: String,
                measured: EditMasks.Snapshot, masks: [String: MaskFile]) {
        (self.version, self.generation, self.made, self.device, self.measured, self.masks) = (version, generation, made, device, measured, masks)
    }

    private enum CodingKeys: String, CodingKey { case version, generation, made, device, measured, masks, versions, earlier, baked, bakeVersion }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        generation = try c.decode(Int.self, forKey: .generation)
        made = try c.decode(Date.self, forKey: .made)
        device = try c.decode(String.self, forKey: .device)
        measured = try c.decode(EditMasks.Snapshot.self, forKey: .measured)
        masks = try c.decode([String: MaskFile].self, forKey: .masks)
        // Records from before per-mask versions: every group at 1.
        versions = try c.decodeIfPresent([String: Int].self, forKey: .versions) ?? [:]
        earlier = try c.decodeIfPresent([String: Earlier].self, forKey: .earlier) ?? [:]
        baked = try c.decodeIfPresent(Bool.self, forKey: .baked) ?? false
        bakeVersion = try c.decodeIfPresent(Int.self, forKey: .bakeVersion)
        // An earlier bake: read as the current one's without the files it changed, so they're
        // made again where needed. Before 2, version 1's Sky (it had `SkyRange`'s refine) and any
        // matted file (an app from before them regenerating a group keeps its matted file as it
        // was); 3, 4 and 5 only add the Subject's and the people's matted files and the depth.
        typealias S = EditMasks.Snapshot
        let bake = bakeVersion ?? 1
        if bake < EditMasks.bakeVersion {
            if bake < 2 {
                let skyBaked = S.baked(S.scene(SceneGroup.sky.rawValue))
                func current(_ files: [String: MaskFile]) -> [String: MaskFile] {
                    files.filter { $0.key != skyBaked && !$0.key.hasPrefix(S.mattedPrefix) }
                }
                masks = current(masks)
                earlier = earlier.mapValues { var e = $0; e.masks = current(e.masks); return e }
            }
            bakeVersion = EditMasks.bakeVersion
        }
        // An app from before M4b2 regenerating the Subject or the people (at any bake) drops
        // their matted files and keeps the people's matte, made from the Subject's: without the
        // Subject's it's dropped too. Then baked only with everything made.
        if masks[S.matted(S.subject)] == nil { masks[S.matted(S.person)] = nil }
        baked = baked && madeAll
    }

    /// The version of a mask group (`MaskRegion.maskGroup`).
    public func version(of group: String) -> Int { versions[group] ?? 1 }

    /// Every mask group measured.
    public var groups: Set<String> { measured.groups(kinds: masks.keys) }

    /// Regenerate of `groups` (docs/MASKS-PLAN.md M3; R6): those groups as `fresh` (measured
    /// now) has them, each a version on and its current version kept as `earlier`; the rest as
    /// they are. The next generation, made by `fresh`'s device at its time.
    public func regenerating(_ groups: Set<String>, from fresh: PhotoMeasurements) -> PhotoMeasurements {
        var out = self
        (out.generation, out.made, out.device) = (generation + 1, fresh.made, fresh.device)
        for group in groups {
            out.earlier[group] = Earlier(version: version(of: group), measured: measured.only(group), masks: masks.inGroup(group))
            out.measured.take(group, from: fresh.measured)
            out.masks = out.masks.replacingGroup(group, from: fresh.masks)
            out.versions[group] = version(of: group) + 1
        }
        // The people's matte is made from both: made again from the current ones.
        typealias S = EditMasks.Snapshot
        if !groups.isDisjoint(with: [S.people, S.subject]) { out.masks[S.matted(S.person)] = nil }
        out.baked = out.madeAll
        return out
    }

    /// The groups whose earlier version `versions` (an edit's, `EditSettings.maskVersions`) asks
    /// for: the ones it names at a version this record keeps as earlier.
    func earlierGroups(for versions: [String: Int]) -> [String] {
        versions.compactMap { group, v in v != version(of: group) && earlier[group]?.version == v ? group : nil }
    }

    /// What the photo's item holds (`LibraryPhotoItem.measurements`): the record's file and what
    /// settles two devices' measurements without reading it.
    public struct Ref: Codable, Sendable, Hashable {
        public var generation: Int
        public var made: Date
        public var device: String
        /// The record's file, "<hash>.json".
        public var file: String
        /// The record's `baked`; nil from before M4.
        public var baked: Bool? = nil
        /// The record's `bakeVersion`; nil from before M4b.
        public var bakeVersion: Int? = nil

        /// Whether the record is baked by the current bake (`PhotoMeasurements.isBaked`).
        public var isBaked: Bool { bake >= EditMasks.bakeVersion }
        var bake: Int { PhotoMeasurements.bake(baked: baked ?? false, version: bakeVersion) }

        /// Of two devices' measurements, the one every device keeps: the latest generation, then
        /// the first measured (then the device, so it's never a tie).
        public static func preferred(_ a: Ref, _ b: Ref) -> Ref {
            if a.generation != b.generation { return a.generation > b.generation ? a : b }
            if a.made != b.made { return a.made < b.made ? a : b }
            if a.device != b.device { return a.device < b.device ? a : b }
            // The same measurement, baked (docs/MASKS-PLAN.md M4) over not yet, then by the later bake.
            if a.bake != b.bake { return a.bake > b.bake ? a : b }
            return a.file <= b.file ? a : b
        }
    }

    /// The record as its file (JSON) and the reference to it, named by its hash.
    public func stored() -> (ref: Ref, data: Data)? {
        guard let data = try? LibraryCoding.encoder().encode(self) else { return nil }
        let name = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + ".json"
        return (Ref(generation: generation, made: made, device: device, file: name, baked: baked, bakeVersion: bakeVersion), data)
    }

    /// Written by a newer app: kept as it is, not read.
    public var isReadable: Bool { version <= Self.currentVersion }

    /// `masks` measured from `source`'s reference decode, as a record and its mask files (PNG,
    /// by file name, "<hash>.png"); only `groups`' masks when given (Regenerate of some). Nil if
    /// a mask can't be read. `removals`: those the masks were measured with (`EditMasks.measure`).
    public static func make(_ masks: EditMasks, of source: EditRenderer.Source, groups: Set<String>? = nil, generation: Int = 1,
                            device: String, made: Date = Date(), removals: [Removal] = []) -> (PhotoMeasurements, [String: Data])? {
        guard var snapshot = masks.snapshot(of: source, removals: removals) else { return nil }
        var files: [String: MaskFile] = [:], data: [String: Data] = [:]
        for (kind, plane) in snapshot.planes where groups?.contains(EditMasks.Snapshot.group(ofKind: kind)) ?? true {
            guard let (file, png) = MaskFile.make(plane) else { return nil }
            files[kind] = file
            if let png { data[file.fileName] = png }
        }
        snapshot.planes = [:]
        // Rounded as the library's dates are, so the record reads back equal.
        var record = PhotoMeasurements(generation: generation, made: LibraryCoding.rounded(made), device: device, measured: snapshot,
                                       masks: files)
        (record.baked, record.bakeVersion) = (!masks.needsBaking, EditMasks.bakeVersion)
        return (record, data)
    }

    /// A record from before the current bake with `masks`' baked and matted masks it lacks added
    /// (`EditMasks.baking`), and their files (PNG, by name): the same masks, generation and
    /// versions; baked unless `masks` still need baking (a matte failed: what was made is kept,
    /// the rest made at a later bake). Nil if a mask can't be read, or nothing was added.
    public func baking(_ masks: EditMasks) -> (PhotoMeasurements, [String: Data])? {
        typealias S = EditMasks.Snapshot
        var out = self, data: [String: Data] = [:]
        var made = masks.baked.map { (S.baked(S.scene($0.key.rawValue)), $0.value) } + masks.matted.map { (S.matted(S.scene($0.key.rawValue)), $0.value) }
        if let subject = masks.mattedSubject { made.append((S.matted(S.subject), subject)) }
        if let person = masks.mattedPerson { made.append((S.matted(S.person), person)) }
        if let depth = masks.depth { made.append((S.baked(S.depth), depth)) }
        for (kind, image) in made where out.masks[kind] == nil {
            guard let plane = MaskPlane(image, depth: .uint8), let (file, png) = MaskFile.make(plane) else { return nil }
            out.masks[kind] = file
            if let png { data[file.fileName] = png }
        }
        (out.baked, out.bakeVersion) = (!masks.needsBaking, EditMasks.bakeVersion)
        guard out != self else { return nil }
        return (out, data)
    }

    /// The files the masks need, by name (none for an empty mask): the current versions', and the
    /// earlier versions `versions` asks for (`earlierGroups`).
    public func files(for versions: [String: Int] = [:]) -> Set<String> {
        Self.names(masks.values, earlierGroups(for: versions).compactMap { earlier[$0] })
    }

    /// Every file the record names, its earlier versions' too.
    public var allFiles: Set<String> { Self.names(masks.values, Array(earlier.values)) }

    private static func names(_ current: Dictionary<String, MaskFile>.Values, _ earlier: [Earlier]) -> Set<String> {
        Set((Array(current) + earlier.flatMap(\.masks.values)).compactMap { $0.isEmpty ? nil : $0.fileName })
    }

    /// The masks back, from their files (`file(name)`, PNG), each group at the version `versions`
    /// names when it's one kept (`earlier`), else the current. Nil if one is missing or unreadable.
    public func masks(for versions: [String: Int] = [:], files file: (String) -> Data?) -> EditMasks? {
        guard isReadable else { return nil }
        var snapshot = measured, files = masks
        let groups = earlierGroups(for: versions)
        for group in groups {
            guard let old = earlier[group] else { continue }
            snapshot.take(group, from: old.measured)
            files = files.replacingGroup(group, from: old.masks)
        }
        // The people's matte is made from the current Subject's: with an earlier Subject, the
        // people as measured.
        typealias S = EditMasks.Snapshot
        if groups.contains(S.subject) { files[S.matted(S.person)] = nil }
        for (kind, ref) in files {
            guard let plane = ref.plane(ref.isEmpty ? nil : file(ref.fileName)) else { return nil }
            snapshot.planes[kind] = plane
        }
        return EditMasks(restoring: snapshot)
    }
}

/// One 8-bit mask as saved: cropped to what's over 0 plus a margin, as a grayscale PNG named by
/// the hash of its pixels, placed back in its frame on reading.
public struct MaskFile: Codable, Sendable, Hashable {
    /// Hex SHA-256 of the frame, the box and the cropped pixels: the file's name. Two devices
    /// measuring the same pixels name the file alike.
    public var hash: String
    /// The whole mask: its origin (image coordinates) and size.
    public var x: Double
    public var y: Double
    public var width: Int
    public var height: Int
    /// The crop, in pixels from the top left; empty when the mask is all 0 (no file).
    public var left: Int
    public var top: Int
    public var boxWidth: Int
    public var boxHeight: Int

    public var isEmpty: Bool { boxWidth == 0 || boxHeight == 0 }
    /// Its file's name: "<hash>.png".
    public var fileName: String { "\(hash).png" }

    static let margin = 8

    /// The file for `plane` (8-bit) and its PNG (nil for an empty mask).
    static func make(_ plane: MaskPlane) -> (MaskFile, Data?)? {
        guard plane.depth == .uint8, plane.data.count == plane.width * plane.height else { return nil }
        let (w, h) = (plane.width, plane.height)
        var (x0, y0, x1, y1) = (w, h, -1, -1)
        plane.data.withUnsafeBytes { (px: UnsafeRawBufferPointer) in
            for y in 0..<h {
                var first = -1, last = -1
                for x in 0..<w where px[y * w + x] > 0 {
                    if first < 0 { first = x }
                    last = x
                }
                guard first >= 0 else { continue }
                (x0, x1) = (min(x0, first), max(x1, last))
                (y0, y1) = (min(y0, y), y)
            }
        }
        var file = MaskFile(hash: "", x: plane.x, y: plane.y, width: w, height: h, left: 0, top: 0, boxWidth: 0, boxHeight: 0)
        guard x1 >= 0 else {
            file.hash = digest(file, Data())
            return (file, nil)
        }
        (x0, y0) = (max(0, x0 - margin), max(0, y0 - margin))
        (x1, y1) = (min(w - 1, x1 + margin), min(h - 1, y1 + margin))
        (file.left, file.top, file.boxWidth, file.boxHeight) = (x0, y0, x1 - x0 + 1, y1 - y0 + 1)
        var crop = Data(count: file.boxWidth * file.boxHeight)
        crop.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            plane.data.withUnsafeBytes { (px: UnsafeRawBufferPointer) in
                for row in 0..<file.boxHeight {
                    let from = (y0 + row) * w + x0
                    out.baseAddress!.advanced(by: row * file.boxWidth).copyMemory(from: px.baseAddress!.advanced(by: from),
                                                                                 byteCount: file.boxWidth)
                }
            }
        }
        guard let png = encodePNG(crop, width: file.boxWidth, height: file.boxHeight) else { return nil }
        file.hash = digest(file, crop)
        return (file, png)
    }

    /// The whole mask from its PNG (nil data for an empty one). Nil if the PNG doesn't read back
    /// at the box's size.
    func plane(_ png: Data?) -> MaskPlane? {
        var full = Data(count: width * height)
        if !isEmpty {
            guard let png, let crop = Self.decodePNG(png, width: boxWidth, height: boxHeight),
                  left + boxWidth <= width, top + boxHeight <= height else { return nil }
            full.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
                crop.withUnsafeBytes { (px: UnsafeRawBufferPointer) in
                    for row in 0..<boxHeight {
                        out.baseAddress!.advanced(by: (top + row) * width + left)
                            .copyMemory(from: px.baseAddress!.advanced(by: row * boxWidth), byteCount: boxWidth)
                    }
                }
            }
        }
        return MaskPlane(x: x, y: y, width: width, height: height, depth: .uint8, data: full)
    }

    private static func digest(_ file: MaskFile, _ crop: Data) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("\(file.width)x\(file.height) \(file.left),\(file.top) \(file.boxWidth)x\(file.boxHeight)\n".utf8))
        hasher.update(data: crop)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func encodePNG(_ bytes: Data, width: Int, height: Int) -> Data? {
        guard let provider = CGDataProvider(data: bytes as CFData),
              let cg = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                               space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, nil)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    /// The PNG's gray levels, rows top first, exactly as stored.
    static func decodePNG(_ png: Data, width: Int, height: Int) -> Data? {
        guard let src = CGImageSourceCreateWithData(png as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil), cg.width == width, cg.height == height else { return nil }
        if cg.bitsPerComponent == 8, cg.bitsPerPixel == 8, let data = cg.dataProvider?.data as Data? {
            guard cg.bytesPerRow != width else { return data.prefix(width * height) }
            var rows = Data(capacity: width * height)
            for row in 0..<height { rows.append(data[row * cg.bytesPerRow..<row * cg.bytesPerRow + width]) }
            return rows
        }
        var px = Data(count: width * height)
        let drawn = px.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) -> Bool in
            guard let ctx = CGContext(data: out.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? px : nil
    }
}
