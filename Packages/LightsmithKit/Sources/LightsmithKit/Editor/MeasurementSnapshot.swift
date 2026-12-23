import CoreImage
import Foundation

/// What a saved measurement of a photo was measured with: the decode's inputs (as
/// `EditSettings.sameDecode` compares them), what the engine measures (`version`), the bundled
/// models and the system (Vision's models change with it). A saved measurement is used only when
/// its key `matches` the settings now, on this system with these models.
///
/// Nothing here saves to disk: the snapshots below are plain `Codable` data, for a cache to
/// keep next to the photo (like `SavedAnalysis` for the culling scores).
public struct MeasurementKey: Codable, Equatable, Sendable {
    /// 1: the first. 2: the masks keep the scene classes (`EditMasks.classes`). 3: and the people
    /// split between the faces (`EditMasks.split`). 4: the split's shares saved whole (3's were 0.299 of
    /// themselves, the guided filter's red read as luma, Dec 18). 5: measured on the lens-corrected decode
    /// (`EditSettings.measuring`, Dec 21). Bump whenever
    /// what's measured changes (the analysis, masks, faces, the scene, Auto's solve), so older
    /// saved measurements are measured again.
    public static let currentVersion = 5

    public var version: Int
    public var system: String
    /// The bundled models' fingerprints (`BundledModel.fingerprint`).
    public var models: [String]
    /// Total exposure (base + Exposure), white balance, noise reduction and removals: what the
    /// decode depends on.
    public var exposure: Double
    public var temperature: Double?
    public var tint: Double?
    public var noise: EditSettings.Noise?
    /// The fills of the removals the decode had (`EditSettings.renderedRemovals`); nil for none,
    /// so keys saved before removals still match.
    public var removals: [String]?
    /// Vignetting's amount when the decode had it (`EditSettings.usesLensShading`); nil without,
    /// so keys saved before it still match.
    public var lensShading: Double?

    /// The key for measurements of a decode with `settings`, now.
    public init(decodedWith settings: EditSettings) {
        version = Self.currentVersion
        system = SavedAnalysis.system
        models = Self.models
        exposure = settings.baseExposure + settings.exposure
        temperature = settings.temperature
        tint = settings.tint
        noise = settings.noise
        let removed = settings.renderedPatches.map(\.hash)
        removals = removed.isEmpty ? nil : removed
        lensShading = settings.usesLensShading ? settings.lensShading : nil
    }

    /// Whether a measurement saved under this key does for `settings` now.
    public func matches(_ settings: EditSettings) -> Bool {
        self == MeasurementKey(decodedWith: settings)
    }

    /// Fingerprints of the bundled models, worked out once.
    public static let models: [String] = ["SceneMasksModel", "FaceLandmarks", "FaceBlendshapes", "HairSegmenter", "SceneLight"]
        .map(BundledModel.fingerprint)
}

/// A one-channel map (a mask, an analysis map) as plain data: 8-bit for masks, 32-bit float
/// where every bit counts (the analysis). Rows top first.
public struct MaskPlane: Codable, Sendable, Equatable {
    public enum Depth: Int, Codable, Sendable { case uint8 = 8, float32 = 32 }

    public var x: Double
    public var y: Double
    public var width: Int
    public var height: Int
    public var depth: Depth
    public var data: Data

    public init(x: Double, y: Double, width: Int, height: Int, depth: Depth, data: Data) {
        (self.x, self.y, self.width, self.height, self.depth, self.data) = (x, y, width, height, depth, data)
    }

    /// `image` (one channel, raw values) rendered straight to 8 bits over its extent, at its
    /// place: no float copy on the way. Nil for an empty or infinite extent.
    public static func eightBit(_ image: CIImage) -> MaskPlane? {
        let e = image.extent
        guard !e.isEmpty, !e.isInfinite, e.width.isFinite, e.height.isFinite else { return nil }
        let rect = e.integral, w = Int(rect.width), h = Int(rect.height)
        var data = Data(count: w * h)
        data.withUnsafeMutableBytes { b in
            EditRenderer.context.render(image, toBitmap: b.baseAddress!, rowBytes: w, bounds: rect, format: .L8, colorSpace: nil)
        }
        return MaskPlane(x: rect.minX, y: rect.minY, width: w, height: h, depth: .uint8, data: data)
    }

    /// The share of it an 8-bit plane covers (0…1): its mean level.
    public var share: Double {
        guard depth == .uint8, !data.isEmpty else { return 0 }
        let sum = data.withUnsafeBytes { $0.reduce(into: UInt64(0)) { $0 += UInt64($1) } }
        return Double(sum) / (255 * Double(data.count))
    }

    /// The red channel of `image` over its extent. Nil for an empty or infinite extent.
    public init?(_ image: CIImage, depth: Depth) {
        let e = image.extent
        guard !e.isEmpty, !e.isInfinite, e.width.isFinite, e.height.isFinite else { return nil }
        let rect = e.integral
        let px = EditRenderer.rgbaFloats(image, bounds: rect, colorSpace: nil)
        let n = Int(rect.width) * Int(rect.height)
        guard px.count == n * 4 else { return nil }
        x = rect.minX
        y = rect.minY
        width = Int(rect.width)
        height = Int(rect.height)
        self.depth = depth
        switch depth {
        case .uint8:
            data = Data((0..<n).map { EditRenderer.maskLevel(px[$0 * 4]) })
        case .float32:
            let values = (0..<n).map { px[$0 * 4] }
            data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        }
    }

    /// Back as a one-channel image (8-bit or float, as saved), at its place.
    public var image: CIImage {
        let image: CIImage
        switch depth {
        case .uint8: image = EditRenderer.maskImage(data, width: width, height: height)
        case .float32:
            image = EditRenderer.lumaImage(data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }, width: width, height: height)
        }
        return image.transformed(by: CGAffineTransform(translationX: x, y: y))
    }
}

extension EditAnalysis {
    /// The analysis as plain data. Its maps are kept at full precision, so a restored analysis
    /// renders exactly as the measured one.
    public struct Snapshot: Codable, Sendable {
        public var key: MeasurementKey
        public var airlight: [Double]
        public var darkChannel: MaskPlane
        public var base: MaskPlane
        public var blackStops: Double
        /// Smart Contrast's (`EditAnalysis.areaLevels`).
        public var areaLevels: MaskPlane
        var decodedWith: EditSettings
    }

    public var snapshot: Snapshot? {
        guard let dark = MaskPlane(darkChannel, depth: .float32), let base = MaskPlane(base, depth: .float32) else { return nil }
        // Its values as they are (rows top first), not an image.
        let levels = MaskPlane(x: 0, y: 0, width: areaLevels.width, height: areaLevels.height, depth: .float32,
                               data: areaLevels.luma.withUnsafeBufferPointer { Data(buffer: $0) })
        return Snapshot(key: MeasurementKey(decodedWith: decodedWith), airlight: [airlight.x, airlight.y, airlight.z],
                        darkChannel: dark, base: base, blackStops: blackStops, areaLevels: levels, decodedWith: decodedWith)
    }

    /// A saved analysis, if it's still good (`MeasurementKey.matches` its own decode).
    public init?(_ snapshot: Snapshot) {
        guard snapshot.key.matches(snapshot.decodedWith), snapshot.airlight.count == 3,
              snapshot.areaLevels.data.count == snapshot.areaLevels.width * snapshot.areaLevels.height * 4 else { return nil }
        self.init(airlight: SIMD3(snapshot.airlight[0], snapshot.airlight[1], snapshot.airlight[2]),
                  darkChannel: snapshot.darkChannel.image, base: snapshot.base.image,
                  blackStops: snapshot.blackStops, areaLevels: AreaTone.Levels(luma: snapshot.areaLevels.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) },
                                              width: snapshot.areaLevels.width, height: snapshot.areaLevels.height), decodedWith: snapshot.decodedWith,
                  // Not saved (the stored format stays): a noise change measures again, once.
                  skipsDetail: false)
    }
}

extension EditMasks {
    /// The masks, faces and the scene as plain data, the masks 8-bit.
    public struct Snapshot: Codable, Sendable, Equatable {
        /// The models and system, and the reference decode's settings (`ReferenceDecode`).
        public var key: MeasurementKey
        /// `ReferenceDecode.version` when measured.
        public var referenceVersion: Int
        /// Every mask, by kind: "person", "skin", "subject", "scene.<SceneGroup>" (the model's
        /// grid), "baked.scene.<SceneGroup>" (`EditMasks.baked`), "matted.scene.<SceneGroup>"
        /// (`EditMasks.matted`), "matted.subject" (`EditMasks.mattedSubject`), "matted.person"
        /// (`EditMasks.mattedPerson`), "baked.depth" (`EditMasks.depth`), "face.<FaceParts.Part>",
        /// "split.<face index>" (`EditMasks.split`'s shares).
        /// `PhotoMeasurements` keeps these as files instead.
        public var planes: [String: MaskPlane] = [:]
        public var people: People?
        public var scene: Scene?
        public var sceneError: String?
        public var subject: Subject?
        public var faces: Faces?
        /// The light and content classes, keyed by `AutoAdjust.SceneClass.rawValue`.
        public var classes: [String: Double]?
        /// `EditMasks.asShot`: Kelvin, tint.
        public var asShot: [Double]?

        /// `classes` by their `AutoAdjust.SceneClass`.
        var sceneClasses: [AutoAdjust.SceneClass: Double] {
            Dictionary(uniqueKeysWithValues: (classes ?? [:]).compactMap { k, v in AutoAdjust.SceneClass(rawValue: k).map { ($0, v) } })
        }

        public struct People: Codable, Sendable, Equatable {
            public var personCoverage: Double
            public var skinCoverage: Double
            public var personMidtone: Double
        }

        public struct Subject: Codable, Sendable, Equatable {
            public var coverage: Double
            public var subjectMidtone: Double
            public var backgroundMidtone: Double
        }

        public struct Scene: Codable, Sendable, Equatable {
            /// Keyed by `SceneGroup.rawValue`; each group's map is `planes["scene.<group>"]`.
            public var coverage: [String: Double]
            public var confident: [String: Double]
            public var midtones: [String: Double]
            public var inferenceSeconds: Double
        }

        public struct Faces: Codable, Sendable, Equatable {
            public var faces: [Face]

            public struct Face: Codable, Sendable, Equatable {
                public var bounds: CGRect
                public var roll: Double
                public var eyesOpen: Double
                public var mouthOpen: Double
                public var points: [CGPoint]
            }
        }

        static let person = "person", skin = "skin", subject = "subject"
        /// The photo's depth (`EditMasks.depth`): made in the bake, its own group.
        static let depth = "depth"
        /// The mask group of the person, skin and face parts (`MaskRegion.maskGroup`).
        static let people = "people"
        static func scene(_ group: String) -> String { "scene.\(group)" }
        static func face(_ part: String) -> String { "face.\(part)" }
        /// A face's share of the people (`PeopleSplit`): "split.<its index>".
        static func split(_ face: Int) -> String { splitPrefix + String(face) }
        static let splitPrefix = "split."
        /// A kind's baked mask (`EditMasks.baked`): "baked.<kind>".
        static func baked(_ kind: String) -> String { bakedPrefix + kind }
        static let bakedPrefix = "baked."
        /// A kind's matted mask (`EditMasks.matted`): "matted.<kind>".
        static func matted(_ kind: String) -> String { mattedPrefix + kind }
        static let mattedPrefix = "matted."
        /// Whether a kind is a baked or matted mask: made from the others (`EditMasks.baking`).
        static func isMade(_ kind: String) -> Bool { kind.hasPrefix(bakedPrefix) || kind.hasPrefix(mattedPrefix) }
        /// The scene group a kind (or mask group) "scene.<group>" names; nil for any other.
        static func sceneGroup(ofKind kind: String) -> String? {
            kind.hasPrefix("scene.") ? String(kind.dropFirst(6)) : nil
        }

        /// The mask group (`MaskRegion.maskGroup`) a plane's kind belongs to: "people" (person,
        /// skin, the face parts), "subject", or "scene.<group>" (its own kind).
        public static func group(ofKind kind: String) -> String {
            if kind.hasPrefix(bakedPrefix) { return group(ofKind: String(kind.dropFirst(bakedPrefix.count))) }
            if kind.hasPrefix(mattedPrefix) { return group(ofKind: String(kind.dropFirst(mattedPrefix.count))) }
            if kind == person || kind == skin || kind.hasPrefix("face.") || kind.hasPrefix(splitPrefix) { return people }
            return kind
        }

        /// The mask groups of `kinds` (planes' or files' kinds), and the people's and subject's
        /// when found.
        func groups<C: Collection<String>>(kinds: C) -> Set<String> {
            var out = Set(kinds.map(Self.group(ofKind:)))
            if people != nil || faces != nil { out.insert(Self.people) }
            if subject != nil { out.insert(Self.subject) }
            return out
        }

        /// `group`'s values (and its planes, when kept here) as `other` has them: Regenerate of
        /// one mask (docs/MASKS-PLAN.md M3). One not in `other` (not found this time) goes.
        mutating func take(_ group: String, from other: Snapshot) {
            planes = planes.replacingGroup(group, from: other.planes)
            switch group {
            case Self.people: (people, faces) = (other.people, other.faces)
            case Self.subject: subject = other.subject
            default:
                guard let g = Self.sceneGroup(ofKind: group) else { return }
                var mine = scene ?? Scene(coverage: [:], confident: [:], midtones: [:], inferenceSeconds: other.scene?.inferenceSeconds ?? 0)
                mine.coverage[g] = other.scene?.coverage[g]
                mine.confident[g] = other.scene?.confident[g]
                mine.midtones[g] = other.scene?.midtones[g]
                scene = mine
            }
        }

        /// Only `group`'s values (and planes): what a record keeps of a group's earlier version.
        func only(_ group: String) -> Snapshot {
            var out = Snapshot(key: key, referenceVersion: referenceVersion, sceneError: nil)
            out.take(group, from: self)
            return out
        }
    }

    /// The masks as plain data, measured from `source`'s reference decode (`ReferenceDecode`).
    /// Nil if a mask can't be read back. `removals`: those the decode had (`measure`).
    public func snapshot(of source: EditRenderer.Source, removals: [Removal] = []) -> Snapshot? {
        typealias S = Snapshot
        var out = Snapshot(key: MeasurementKey(decodedWith: ReferenceDecode.settings(for: source, removals: removals)),
                           referenceVersion: ReferenceDecode.version, sceneError: sceneError)
        out.classes = Dictionary(uniqueKeysWithValues: classes.map { ($0.key.rawValue, $0.value) })
        out.asShot = [asShot.kelvin, asShot.tint]
        func add(_ kind: String, _ image: CIImage) -> Bool {
            guard let plane = MaskPlane(image, depth: .uint8) else { return false }
            out.planes[kind] = plane
            return true
        }
        if let people {
            guard add(S.person, people.person), add(S.skin, people.skin) else { return nil }
            for (i, share) in (split?.shares ?? []).enumerated() { guard add(S.split(i), share) else { return nil } }
            if let mattedPerson { guard add(S.matted(S.person), mattedPerson) else { return nil } }
            out.people = .init(personCoverage: people.personCoverage, skinCoverage: people.skinCoverage,
                               personMidtone: people.personTones.midtone)
        }
        if let subject {
            guard add(S.subject, subject.subject) else { return nil }
            if let mattedSubject { guard add(S.matted(S.subject), mattedSubject) else { return nil } }
            out.subject = .init(coverage: subject.coverage, subjectMidtone: subject.subjectTones.midtone,
                                backgroundMidtone: subject.backgroundTones.midtone)
        }
        if let scene {
            for (group, map) in scene.maps { guard add(S.scene(group.rawValue), map) else { return nil } }
            for (group, mask) in baked { guard add(S.baked(S.scene(group.rawValue)), mask) else { return nil } }
            for (group, mask) in matted { guard add(S.matted(S.scene(group.rawValue)), mask) else { return nil } }
            out.scene = .init(coverage: Dictionary(uniqueKeysWithValues: scene.coverage.map { ($0.key.rawValue, $0.value) }),
                              confident: Dictionary(uniqueKeysWithValues: scene.confident.map { ($0.key.rawValue, $0.value) }),
                              midtones: Dictionary(uniqueKeysWithValues: scene.tones.map { ($0.key.rawValue, $0.value.midtone) }),
                              inferenceSeconds: scene.inferenceSeconds)
        }
        if let depth { guard add(S.baked(S.depth), depth) else { return nil } }
        if let faces {
            for (part, mask) in faces.masks { guard add(S.face(part.rawValue), mask) else { return nil } }
            out.faces = .init(faces: faces.faces.map { .init(bounds: $0.bounds, roll: $0.roll, eyesOpen: $0.eyesOpen,
                                                             mouthOpen: $0.mouthOpen, points: $0.points) })
        }
        return out
    }

    /// Saved masks of `source`, if still good: measured from its reference decode as it is now,
    /// with these models on this system (`MeasurementKey`).
    public init?(_ snapshot: Snapshot, of source: EditRenderer.Source) {
        guard snapshot.key.matches(ReferenceDecode.settings(for: source)), snapshot.referenceVersion == ReferenceDecode.version
        else { return nil }
        self.init(restoring: snapshot)
        // Saved before masks carried it: the source's own, as measuring would set it.
        if snapshot.asShot == nil { asShot = (source.asShotTemperature, source.asShotTint) }
    }

    /// The masks as saved, whatever they were measured with (`PhotoMeasurements`: saved masks
    /// stay until regenerated). Nil if a mask the snapshot names has no plane.
    init?(restoring snapshot: Snapshot) {
        typealias S = Snapshot
        let planes = snapshot.planes
        var people: PeopleMask?
        if let p = snapshot.people {
            guard let person = planes[S.person], let skin = planes[S.skin] else { return nil }
            people = PeopleMask(person: person.image, skin: skin.image, personCoverage: p.personCoverage,
                                skinCoverage: p.skinCoverage, personTones: RegionTones(midtone: p.personMidtone))
        }
        func groups<T>(_ d: [String: T]) -> [SceneGroup: T] {
            Dictionary(uniqueKeysWithValues: d.compactMap { k, v in SceneGroup(rawValue: k).map { ($0, v) } })
        }
        let scene = snapshot.scene.map { s -> SceneMask in
            let maps = Dictionary(uniqueKeysWithValues: planes.compactMap { kind, plane -> (SceneGroup, CIImage)? in
                guard let name = S.sceneGroup(ofKind: kind), let group = SceneGroup(rawValue: name) else { return nil }
                return (group, plane.image)
            })
            return SceneMask(maps: maps, coverage: groups(s.coverage), confident: groups(s.confident),
                             tones: groups(s.midtones).mapValues { RegionTones(midtone: $0) },
                             inferenceSeconds: s.inferenceSeconds)
        }
        self.init(people: people, scene: scene, sceneError: snapshot.sceneError)
        func made(_ prefix: String) -> [SceneGroup: CIImage] {
            Dictionary(uniqueKeysWithValues: planes.compactMap { kind, plane -> (SceneGroup, CIImage)? in
                guard kind.hasPrefix(prefix), let name = S.sceneGroup(ofKind: String(kind.dropFirst(prefix.count))),
                      let group = SceneGroup(rawValue: name) else { return nil }
                return (group, plane.image)
            })
        }
        baked = made(S.bakedPrefix)
        depth = planes[S.baked(S.depth)]?.image
        if people != nil { mattedPerson = planes[S.matted(S.person)]?.image }
        matted = made(S.mattedPrefix)
        if let s = snapshot.subject {
            guard let plane = planes[S.subject] else { return nil }
            subject = SubjectMask(subject: plane.image, coverage: s.coverage, subjectTones: RegionTones(midtone: s.subjectMidtone),
                                  backgroundTones: RegionTones(midtone: s.backgroundMidtone))
            mattedSubject = planes[S.matted(S.subject)]?.image
        }
        classes = snapshot.sceneClasses
        if let a = snapshot.asShot, a.count == 2 { asShot = (a[0], a[1]) }
        faces = snapshot.faces.map { f in
            FaceParts(faces: f.faces.map { .init(bounds: $0.bounds, roll: $0.roll, eyesOpen: $0.eyesOpen,
                                                 mouthOpen: $0.mouthOpen, points: $0.points) },
                      masks: Dictionary(uniqueKeysWithValues: planes.compactMap { kind, plane -> (FaceParts.Part, CIImage)? in
                          guard kind.hasPrefix("face."), let part = FaceParts.Part(rawValue: String(kind.dropFirst(5))) else { return nil }
                          return (part, plane.image)
                      }))
        }
        // All the faces' shares, or none (a share missing would shift the others' faces).
        if people != nil, let count = faces?.faces.count, count > 0 {
            let shares = (0..<count).compactMap { planes[S.split($0)]?.image }
            if shares.count == count { split = PeopleSplit(shares: shares) }
        }
    }
}

extension AutoAdjust {
    /// Auto's solve as plain data: its values, why, and the light and content it read. Applied
    /// to the edit it was solved for (`settings(on:)`); its regions (A5) are added from the masks
    /// as usual.
    public struct SolveSnapshot: Codable, Sendable, Equatable {
        public var key: MeasurementKey
        public var values: Values
        public var notes: [String]
        /// Keyed by `SceneClass.rawValue`.
        public var classes: [String: Double]

        public init(_ result: Result, decodedWith settings: EditSettings) {
            key = MeasurementKey(decodedWith: settings)
            values = result.values
            notes = result.notes
            classes = Dictionary(uniqueKeysWithValues: result.classes.map { ($0.key.rawValue, $0.value) })
        }

        /// The light and content read.
        public var sceneClasses: [SceneClass: Double] {
            Dictionary(uniqueKeysWithValues: classes.compactMap { k, v in SceneClass(rawValue: k).map { ($0, v) } })
        }

        /// `edit` with Auto's values.
        public func settings(on edit: EditSettings) -> EditSettings { values.applied(to: edit) }
    }
}

extension Dictionary where Key == String {
    /// The entries whose kind (a plane's or mask file's) is in mask `group`
    /// (`EditMasks.Snapshot.group(ofKind:)`).
    func inGroup(_ group: String) -> Self { filter { EditMasks.Snapshot.group(ofKind: $0.key) == group } }

    /// `group`'s entries as `other` has them, the rest as they are.
    func replacingGroup(_ group: String, from other: Self) -> Self {
        filter { EditMasks.Snapshot.group(ofKind: $0.key) != group }.merging(other.inGroup(group)) { $1 }
    }
}
