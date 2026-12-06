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
    /// 1: the first. 2: the masks keep the scene classes (`EditMasks.classes`). Bump whenever
    /// what's measured changes (the analysis, masks, faces, the scene, Auto's solve), so older
    /// saved measurements are measured again.
    public static let currentVersion = 2

    public var version: Int
    public var system: String
    /// The bundled models' fingerprints (`BundledModel.fingerprint`).
    public var models: [String]
    /// Total exposure (base + Exposure), white balance and noise reduction: what the decode
    /// depends on.
    public var exposure: Double
    public var temperature: Double?
    public var tint: Double?
    public var noise: EditSettings.Noise?

    /// The key for measurements of a decode with `settings`, now.
    public init(decodedWith settings: EditSettings) {
        version = Self.currentVersion
        system = SavedAnalysis.system
        models = Self.models
        exposure = settings.baseExposure + settings.exposure
        temperature = settings.temperature
        tint = settings.tint
        noise = settings.noise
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
            data = Data((0..<n).map { UInt8((min(max(px[$0 * 4], 0), 1) * 255).rounded()) })
        case .float32:
            let values = (0..<n).map { px[$0 * 4] }
            data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        }
    }

    /// Back as a one-channel float image (as the measurements make them), at its place.
    public var image: CIImage {
        let values: [Float]
        switch depth {
        case .uint8: values = data.map { Float($0) / 255 }
        case .float32: values = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        return EditRenderer.lumaImage(values, width: width, height: height)
            .transformed(by: CGAffineTransform(translationX: x, y: y))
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
        var decodedWith: EditSettings
    }

    public var snapshot: Snapshot? {
        guard let dark = MaskPlane(darkChannel, depth: .float32), let base = MaskPlane(base, depth: .float32) else { return nil }
        return Snapshot(key: MeasurementKey(decodedWith: decodedWith), airlight: [airlight.x, airlight.y, airlight.z],
                        darkChannel: dark, base: base, blackStops: blackStops, decodedWith: decodedWith)
    }

    /// A saved analysis, if it's still good (`MeasurementKey.matches` its own decode).
    public init?(_ snapshot: Snapshot) {
        guard snapshot.key.matches(snapshot.decodedWith), snapshot.airlight.count == 3 else { return nil }
        self.init(airlight: SIMD3(snapshot.airlight[0], snapshot.airlight[1], snapshot.airlight[2]),
                  darkChannel: snapshot.darkChannel.image, base: snapshot.base.image,
                  blackStops: snapshot.blackStops, decodedWith: snapshot.decodedWith)
    }
}

extension EditMasks {
    /// The masks, faces and the scene as plain data, the masks 8-bit.
    public struct Snapshot: Codable, Sendable {
        /// The models and system, and the reference decode's settings (`ReferenceDecode`).
        public var key: MeasurementKey
        public var reference: ReferenceDecode.Key
        public var people: People?
        public var scene: Scene?
        public var sceneError: String?
        public var subject: Subject?
        public var faces: Faces?
        /// The light and content classes, keyed by `AutoAdjust.SceneClass.rawValue`.
        public var classes: [String: Double]?
        /// `EditMasks.asShot`: Kelvin, tint.
        public var asShot: [Double]?

        public struct People: Codable, Sendable {
            public var person: MaskPlane
            public var skin: MaskPlane
            public var personCoverage: Double
            public var skinCoverage: Double
            public var personMidtone: Double
        }

        public struct Subject: Codable, Sendable {
            public var subject: MaskPlane
            public var coverage: Double
            public var subjectMidtone: Double
            public var backgroundMidtone: Double
        }

        public struct Scene: Codable, Sendable {
            /// Keyed by `SceneGroup.rawValue`.
            public var maps: [String: MaskPlane]
            public var coverage: [String: Double]
            public var confident: [String: Double]
            public var midtones: [String: Double]
            public var inferenceSeconds: Double
        }

        public struct Faces: Codable, Sendable {
            public var faces: [Face]
            /// Keyed by `FaceParts.Part.rawValue`.
            public var masks: [String: MaskPlane]

            public struct Face: Codable, Sendable {
                public var bounds: CGRect
                public var roll: Double
                public var eyesOpen: Double
                public var mouthOpen: Double
                public var points: [CGPoint]
            }
        }
    }

    /// The masks as plain data, measured from `source`'s reference decode (`ReferenceDecode`).
    /// Nil if a mask can't be read back.
    public func snapshot(of source: EditRenderer.Source) -> Snapshot? {
        var out = Snapshot(key: MeasurementKey(decodedWith: ReferenceDecode.settings(for: source)),
                           reference: reference ?? ReferenceDecode.key(for: source), sceneError: sceneError)
        out.classes = Dictionary(uniqueKeysWithValues: classes.map { ($0.key.rawValue, $0.value) })
        out.asShot = [asShot.kelvin, asShot.tint]
        if let people {
            guard let person = MaskPlane(people.person, depth: .uint8), let skin = MaskPlane(people.skin, depth: .uint8)
            else { return nil }
            out.people = .init(person: person, skin: skin, personCoverage: people.personCoverage,
                               skinCoverage: people.skinCoverage, personMidtone: people.personTones.midtone)
        }
        if let subject {
            guard let plane = MaskPlane(subject.subject, depth: .uint8) else { return nil }
            out.subject = .init(subject: plane, coverage: subject.coverage, subjectMidtone: subject.subjectTones.midtone,
                                backgroundMidtone: subject.backgroundTones.midtone)
        }
        if let scene {
            var maps: [String: MaskPlane] = [:]
            for (group, map) in scene.maps {
                guard let plane = MaskPlane(map, depth: .uint8) else { return nil }
                maps[group.rawValue] = plane
            }
            out.scene = .init(maps: maps,
                              coverage: Dictionary(uniqueKeysWithValues: scene.coverage.map { ($0.key.rawValue, $0.value) }),
                              confident: Dictionary(uniqueKeysWithValues: scene.confident.map { ($0.key.rawValue, $0.value) }),
                              midtones: Dictionary(uniqueKeysWithValues: scene.tones.map { ($0.key.rawValue, $0.value.midtone) }),
                              inferenceSeconds: scene.inferenceSeconds)
        }
        if let faces {
            var masks: [String: MaskPlane] = [:]
            for (part, mask) in faces.masks {
                guard let plane = MaskPlane(mask, depth: .uint8) else { return nil }
                masks[part.rawValue] = plane
            }
            out.faces = .init(faces: faces.faces.map { .init(bounds: $0.bounds, roll: $0.roll, eyesOpen: $0.eyesOpen,
                                                             mouthOpen: $0.mouthOpen, points: $0.points) },
                              masks: masks)
        }
        return out
    }

    /// Saved masks of `source`, if still good: measured from its reference decode as it is now,
    /// with these models on this system (`MeasurementKey`).
    public init?(_ snapshot: Snapshot, of source: EditRenderer.Source) {
        guard snapshot.key.matches(ReferenceDecode.settings(for: source)), snapshot.reference == ReferenceDecode.key(for: source)
        else { return nil }
        let people = snapshot.people.map {
            PeopleMask(person: $0.person.image, skin: $0.skin.image, personCoverage: $0.personCoverage,
                       skinCoverage: $0.skinCoverage, personTones: RegionTones(midtone: $0.personMidtone))
        }
        let scene = snapshot.scene.map { s -> SceneMask in
            func groups<T>(_ d: [String: T]) -> [SceneGroup: T] {
                Dictionary(uniqueKeysWithValues: d.compactMap { k, v in SceneGroup(rawValue: k).map { ($0, v) } })
            }
            return SceneMask(maps: groups(s.maps).mapValues(\.image), coverage: groups(s.coverage),
                             confident: groups(s.confident), tones: groups(s.midtones).mapValues { RegionTones(midtone: $0) },
                             inferenceSeconds: s.inferenceSeconds)
        }
        self.init(people: people, scene: scene, sceneError: snapshot.sceneError, reference: snapshot.reference)
        subject = snapshot.subject.map {
            SubjectMask(subject: $0.subject.image, coverage: $0.coverage, subjectTones: RegionTones(midtone: $0.subjectMidtone),
                        backgroundTones: RegionTones(midtone: $0.backgroundMidtone))
        }
        classes = Dictionary(uniqueKeysWithValues: (snapshot.classes ?? [:]).compactMap { k, v in
            AutoAdjust.SceneClass(rawValue: k).map { ($0, v) }
        })
        if let a = snapshot.asShot, a.count == 2 { asShot = (a[0], a[1]) }
        faces = snapshot.faces.map { f in
            FaceParts(faces: f.faces.map { .init(bounds: $0.bounds, roll: $0.roll, eyesOpen: $0.eyesOpen,
                                                 mouthOpen: $0.mouthOpen, points: $0.points) },
                      masks: Dictionary(uniqueKeysWithValues: f.masks.compactMap { k, v in
                          FaceParts.Part(rawValue: k).map { ($0, v.image) }
                      }))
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
