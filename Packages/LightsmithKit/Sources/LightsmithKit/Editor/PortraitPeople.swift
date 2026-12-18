import CoreGraphics
import Foundation

/// One of Portrait's sliders (docs/PORTRAIT-PLAN.md), as a stable id: what a person's own value
/// (`PortraitPerson`) is kept under, and the list the renderer, paste and both editors share.
/// Person's and Skin's are their layers' (`MaskRegion.person`, `.skin`); the rest Face Enhance's.
/// Not People's Lens Blur from older edits: All's alone (it's taken out, not set per person).
public enum PortraitControl: String, CaseIterable, Codable, Sendable, Hashable {
    case personExposure = "person.exposure", personContrast = "person.contrast"
    case personHighlights = "person.highlights", personShadows = "person.shadows"
    /// Skin's Highlights is Shine.
    case skinHighlights = "skin.highlights", skinUniformity = "skin.uniformity"
    case skinTemperature = "skin.temperature", skinTint = "skin.tint", skinSaturation = "skin.saturation"
    case faceSkin, faceBlemishes, faceBrowShadow, faceUnderEyes, faceEyeWhites, faceIris, faceLips, faceTeeth
    case faceHairDefinition, faceHairColor

    /// A Person or Skin slider: its layer's region and slider.
    public var layer: (region: MaskRegion, slider: MaskSlider)? {
        switch self {
        case .personExposure: return (.person, .exposure)
        case .personContrast: return (.person, .contrast)
        case .personHighlights: return (.person, .highlights)
        case .personShadows: return (.person, .shadows)
        case .skinHighlights: return (.skin, .highlights)
        case .skinUniformity: return (.skin, .uniformity)
        case .skinTemperature: return (.skin, .temperature)
        case .skinTint: return (.skin, .tint)
        case .skinSaturation: return (.skin, .saturation)
        default: return nil
        }
    }

    /// The control for a layer's slider, if it's one of Portrait's.
    public init?(_ region: MaskRegion, _ slider: MaskSlider) {
        guard let c = Self.allCases.first(where: { $0.layer.map { $0.region == region && $0.slider == slider } ?? false })
        else { return nil }
        self = c
    }

    /// A Face Enhance amount: its field.
    public var face: WritableKeyPath<EditSettings, Double>? {
        switch self {
        case .faceSkin: return \.faceSkin
        case .faceBlemishes: return \.faceBlemishes
        case .faceBrowShadow: return \.faceBrowShadow
        case .faceUnderEyes: return \.faceUnderEyes
        case .faceEyeWhites: return \.faceEyeWhites
        case .faceIris: return \.faceIris
        case .faceLips: return \.faceLips
        case .faceTeeth: return \.faceTeeth
        case .faceHairDefinition: return \.faceHairDefinition
        case .faceHairColor: return \.faceHairColor
        default: return nil
        }
    }

    /// Face Enhance's controls.
    public static let faceControls = allCases.filter { $0.face != nil }

    /// A Face Enhance control's whole name, as paste and Claude's tools give it (the editors
    /// shorten Hair's two under their heading).
    public var faceTitle: String? {
        switch self {
        case .faceSkin: return "Smooth Skin"
        case .faceBlemishes: return "Blemishes"
        case .faceBrowShadow: return "Brow Shadow"
        case .faceUnderEyes: return "Under Eyes"
        case .faceEyeWhites: return "Eye Whites"
        case .faceIris: return "Iris"
        case .faceLips: return "Lips"
        case .faceTeeth: return "Teeth"
        case .faceHairDefinition: return "Hair Definition"
        case .faceHairColor: return "Hair Color"
        default: return nil
        }
    }

    /// Its value's range: Face Enhance 0…1; a layer slider's on its region.
    public var range: ClosedRange<Double> {
        layer.map { $0.slider.range(in: $0.region) } ?? SliderRange.unit
    }
}

/// Where a face is in the picture, to find it again when the photo's faces are measured anew (a
/// new Vision, another size can reorder them): its middle, as shares of the decode's width and
/// height (top-left origin), and its width as a share of the decode's width.
public struct FaceKey: Codable, Sendable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double

    public init(x: Double, y: Double, width: Double) {
        (self.x, self.y, self.width) = (x, y, width)
    }

    /// A measured face's key, over a picture `size` (pixels).
    public init(_ face: FaceParts.Face, in size: CGSize) {
        let w = max(size.width, 1), h = max(size.height, 1)
        self.init(x: face.bounds.midX / w, y: face.bounds.midY / h, width: face.bounds.width / w)
    }

    /// Whether `other` (a measured face's key) is this face: its middle within half its width,
    /// its width within 1.5×.
    func matches(_ other: FaceKey) -> Bool {
        let ratio = other.width / max(width, 1e-9)
        return hypot(other.x - x, other.y - y) <= max(width, other.width) / 2 && ratio <= 1.5 && ratio >= 1 / 1.5
    }
}

/// A person's own Portrait values: the sliders moved for them (`values`); the rest follow All
/// (the Person and Skin layers and the Face Enhance fields).
public struct PortraitPerson: Codable, Sendable, Equatable {
    public var face: FaceKey
    public var values: [PortraitControl: Double]

    public init(face: FaceKey, values: [PortraitControl: Double] = [:]) {
        (self.face, self.values) = (face, values)
    }

    private enum CodingKeys: String, CodingKey { case face, values }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        face = try c.decode(FaceKey.self, forKey: .face)
        // A control this app doesn't know (a newer app's) is left out.
        let raw = try c.decodeIfPresent([String: Double].self, forKey: .values) ?? [:]
        values = Dictionary(uniqueKeysWithValues: raw.compactMap { k, v in PortraitControl(rawValue: k).map { ($0, v) } })
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(face, forKey: .face)
        try c.encode(Dictionary(uniqueKeysWithValues: values.map { ($0.key.rawValue, $0.value) }), forKey: .values)
    }
}

extension EditSettings {
    // MARK: Portrait's values, All's and each person's

    /// All's value of a Portrait slider: its layer's, or its Face Enhance field.
    public func allValue(_ control: PortraitControl) -> Double {
        if let l = control.layer { return self[l.region][keyPath: l.slider.keyPath] }
        return control.face.map { self[keyPath: $0] } ?? 0
    }

    /// A Portrait slider's value for `person` (nil: All): theirs when they have it, else All's.
    public func value(_ control: PortraitControl, person: FaceKey? = nil) -> Double {
        person.flatMap { self.person($0)?.values[control] } ?? allValue(control)
    }

    /// Sets All's value (`person` nil), which every person without their own follows, or
    /// `person`'s own (none when it's All's).
    public mutating func setValue(_ control: PortraitControl, _ value: Double, person: FaceKey? = nil) {
        guard let person else {
            if let l = control.layer {
                self[l.region][keyPath: l.slider.keyPath] = value
            } else if let path = control.face {
                self[keyPath: path] = value
            }
            return
        }
        // All's value is a person's default: set back to it (a reset), they follow All again.
        guard abs(value - allValue(control)) > 1e-9 else { return clearOverride(control, person: person) }
        var people = portraitPeople
        if let i = people.firstIndex(where: { $0.face == person }) {
            people[i].values[control] = value
        } else {
            people.append(PortraitPerson(face: person, values: [control: value]))
        }
        portraitPeople = people
        // A person's Person or Skin value renders through the People layers: they must be there.
        if control.layer != nil, layerIndex(.person) == nil { addLayer(.person) }
    }

    /// `person` follows All again on `control`.
    public mutating func clearOverride(_ control: PortraitControl, person: FaceKey) {
        portraitPeople = portraitPeople.compactMap { p in
            guard p.face == person else { return p }
            var p = p
            p.values[control] = nil
            return p.values.isEmpty ? nil : p
        }
    }

    /// `person` follows All again on every slider.
    public mutating func resetPortrait(person: FaceKey) {
        portraitPeople.removeAll { $0.face == person }
    }

    /// The person kept under `key`, if they have values of their own.
    func person(_ key: FaceKey) -> PortraitPerson? { portraitPeople.first { $0.face == key } }

    /// Whether some person's own value changes the picture where All's doesn't: what keeps the
    /// People layers and Face Enhance rendering (`activeLayers`, `usesFaces`) with All at nothing.
    func overrides(where pick: (PortraitControl) -> Bool) -> Bool {
        portraitPeople.contains { $0.values.contains { pick($0.key) && abs($0.value) > 0.001 } }
    }

    /// The people matched to `faces` (measured over a picture `size`): each face's index and its
    /// person's values, nearest first; two people never take one face. A person whose face isn't
    /// found keeps their values in the edit but renders nowhere.
    public func portraitPeople(on faces: [FaceParts.Face], in size: CGSize) -> [Int: PortraitPerson] {
        guard !portraitPeople.isEmpty, !faces.isEmpty else { return [:] }
        let keys = faces.map { FaceKey($0, in: size) }
        var pairs: [(distance: Double, person: Int, face: Int)] = []
        for (p, person) in portraitPeople.enumerated() {
            for (f, key) in keys.enumerated() where person.face.matches(key) {
                pairs.append((hypot(key.x - person.face.x, key.y - person.face.y), p, f))
            }
        }
        var out: [Int: PortraitPerson] = [:], used = Set<Int>()
        for pair in pairs.sorted(by: { $0.distance < $1.distance }) where out[pair.face] == nil && !used.contains(pair.person) {
            out[pair.face] = portraitPeople[pair.person]
            used.insert(pair.person)
        }
        return out
    }
}

/// One face in the editors' strip (docs/PER-PERSON-PLAN.md): its index in the masks' faces, the
/// key its person is kept under, its square in the finished picture, and whether its person has
/// values of their own (the square's dot).
public struct PortraitFace: Equatable, Sendable {
    public let index: Int
    public let key: FaceKey
    /// Normalized, top-left origin (the box round it after rotation): `faceFraming` × the face's
    /// longer side, centred on it, as the strip crops it and the editors zoom to it.
    public let square: CGRect
    public let hasOverrides: Bool
}

extension EditSettings {
    // MARK: The editors' strip and zoom

    /// The faces in `found` that show in the finished picture (their middle not cropped away),
    /// largest first, each matched to its person once. `source`: the photo's size. None without a
    /// person mask: no one's share of the people can be told (`PeopleSplit`).
    public func portraitFaces(found: EditMasks?, source: CGSize) -> [PortraitFace] {
        guard found?.people != nil, let faces = found?.faces?.faces, !faces.isEmpty, let size = found?.pictureSize,
              size.width > 0, size.height > 0 else { return [] }
        let people = portraitPeople(on: faces, in: size)
        return faces.indices.compactMap { i in
            let b = faces[i].bounds, half = max(b.width, b.height) * Self.faceFraming / 2
            let points = [CGPoint(x: b.midX, y: b.midY),
                          CGPoint(x: b.midX - half, y: b.midY - half), CGPoint(x: b.midX + half, y: b.midY - half),
                          CGPoint(x: b.midX - half, y: b.midY + half), CGPoint(x: b.midX + half, y: b.midY + half)]
                .map { CGPoint(x: $0.x / size.width, y: $0.y / size.height) }
            let shown = EditRenderer.shownPoints(points, settings: self, size: source, cropShown: true)
            guard (0...1).contains(shown[0].x), (0...1).contains(shown[0].y) else { return nil }
            let xs = shown.dropFirst().map(\.x), ys = shown.dropFirst().map(\.y)
            let square = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
            let person = people[i]
            return PortraitFace(index: i, key: person?.face ?? FaceKey(faces[i], in: size), square: square,
                                hasOverrides: !(person?.values.isEmpty ?? true))
        }
    }

    /// A face's square in its longer sides: a little room round it.
    public static let faceFraming = 1.6
}

extension EditMasks {
    /// The size the masks were measured over (the fixed decode), pixels: what faces and people
    /// are placed in.
    public var pictureSize: CGSize? {
        people?.person.extent.size ?? faces?.masks.values.first?.extent.size
    }

    /// Faces and people found but not yet split (masks saved before `MeasurementKey` 3):
    /// `PhotoReading.measuringSplit` fills it in.
    public var lacksSplit: Bool { split == nil && people != nil && faces?.faces.isEmpty == false }
}

/// An editor's splitting of the people in masks saved before they were split (`EditMasks.lacksSplit`),
/// for Portrait's people: not saved, measured again the next time the photo opens. One at a time;
/// `reset()` when the photo changes, so a split measured for the one before is dropped.
public struct SplitMeasuring: Sendable {
    /// People couldn't be told apart in these masks: Portrait's strip isn't shown.
    public private(set) var failed = false
    private var running = false
    private var ticket = 0

    public init() {}

    /// The masks to split, and the ticket `finish` takes back, when `masks` lack a split, none is
    /// being measured and it hasn't failed. `wanted`: Portrait open, or people with their own values.
    public mutating func start(_ masks: EditMasks?, wanted: Bool) -> (masks: EditMasks, ticket: Int)? {
        guard wanted, !running, !failed, let masks, masks.lacksSplit else { return nil }
        running = true
        return (masks, ticket)
    }

    /// `current` with `measured`'s split, or nil when there's nothing to show: the photo changed
    /// since `start`, `current` is split already, or the people couldn't be split (`failed`).
    public mutating func finish(_ measured: EditMasks, ticket: Int, into current: EditMasks?) -> EditMasks? {
        guard ticket == self.ticket else { return nil }
        running = false
        guard var current, current.split == nil else { return nil }
        guard let split = measured.split else { failed = true; return nil }
        current.split = split
        return current
    }

    public mutating func reset() { self = SplitMeasuring(ticket: ticket + 1) }

    private init(ticket: Int) { self.ticket = ticket }
}
