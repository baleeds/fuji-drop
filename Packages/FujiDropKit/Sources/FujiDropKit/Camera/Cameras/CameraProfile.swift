import Foundation
import ImageIO

/// What the app knows about the camera that made a file, as adapters (`docs/CAMERAS-PLAN.md`):
/// a `Make` (Fujifilm, Nikon), the `Body` (X-T1, D7200) and its `Sensor`. Each layer fills in
/// the `CameraTraits` it knows; a trait falls through body → sensor → make → the generic
/// camera's (each capability's default: Core Image's own brightness and noise).
/// Call sites ask for a capability (`linearProcessing`, `startExposure`, `noise(iso:)`), never
/// which camera it is.
public struct CameraProfile: Sendable {
    public let make: Make?
    public let body: Body?
    public let sensor: Sensor?
    /// The model as the make names it ("X-T1", "D7200"); empty if unknown.
    public let model: String

    public init(make: Make?, model: String, body: Body?, sensor: Sensor?) {
        self.make = make
        self.model = model
        self.body = body
        self.sensor = sensor
    }

    /// A trait from the most specific layer that has it; nil for the generic camera's.
    func trait<T>(_ key: KeyPath<CameraTraits, T?>) -> T? {
        body?.traits[keyPath: key] ?? sensor?.traits[keyPath: key] ?? make?.traits[keyPath: key]
    }

    // MARK: Capabilities

    /// The LibRaw path (DNG saves, merges), if this camera's files can take it: X-Trans only.
    public var linearProcessing: LinearProcessing? { sensor?.linearProcessing }

    /// A new edit's starting exposure over Core Image's linear decode, before any maker-note
    /// push (Fujifilm DR): where a photo matches the camera's JPEG (`FilmPathProbeTests`).
    /// Generic: 0, Core Image's own brightness.
    public var startExposure: Double { trait(\.startExposure) ?? 0 }

    /// Starting noise reduction for a frame at `iso`; nil (generic) to keep Core Image's own.
    public func noise(iso: Double?) -> EditSettings.Noise? { trait(\.noise)?.start(iso: iso) }

    /// What the make's maker note in one of its own RAWs says (settings for Info, a DR push):
    /// the file's container finds the bytes (`RAWContainers.makerNote`), the make parses them. Nil
    /// for the make's other files (our DNGs, its JPEGs), a make that reads none, or a RAW
    /// without one. Reads the file: blocking.
    public func makerNotes(of url: URL) -> MakerNotes? {
        guard let make, let parse = make.makerNotes, make.rawExtensions.contains(url.pathExtension.uppercased()),
              let bytes = RAWContainers.makerNote(in: url) else { return nil }
        return parse(bytes)
    }

    /// When positive Texture and Sharpening are held back for noise (`DetailTuning`); generic:
    /// `.standard`.
    public var detailNoise: DetailNoise { trait(\.detailNoise) ?? .standard }

    /// A body whose frames decode to ~240 MB (40 MP and up): a 3-frame merge may run the
    /// phone out of memory.
    public var isHighResolution: Bool { (sensor?.megapixels ?? 0) >= 40 }

    /// "X-T1", "Nikon D7200", or the make alone when the model is unknown.
    public var displayName: String {
        guard let make else { return model.isEmpty ? "This camera" : model }
        if model.isEmpty { return make.displayName }
        return make.showsNameWithModel ? "\(make.displayName) \(model)" : model
    }
}

/// What a layer (make, sensor, body) may know; nil where it has nothing to add.
public struct CameraTraits: Sendable {
    public var startExposure: Double?
    public var noise: NoiseTable?
    public var detailNoise: DetailNoise?

    public init(startExposure: Double? = nil, noise: NoiseTable? = nil, detailNoise: DetailNoise? = nil) {
        self.startExposure = startExposure
        self.noise = noise
        self.detailNoise = detailNoise
    }
}

/// How a camera's RAWs can go through LibRaw (`XTransDecoder`, `DNGConverter`, merges).
public enum LinearProcessing: Sendable, Equatable {
    case xTrans
}

/// A camera maker: how it names its bodies, what it knows about them, and its defaults. A
/// class: a registry entry every profile (and so every `Shot`) points to, not copies.
public final class Make: Sendable {
    /// "fujifilm", "nikon".
    public let id: String
    /// "Fujifilm", "Nikon".
    public let displayName: String
    /// Upper-case prefixes of the EXIF Make ("NIKON CORPORATION") or of a model or device name
    /// that includes the maker ("FUJIFILM X-T1", "NIKON D7200").
    public let names: [String]
    /// "Nikon D7200" rather than "D7200" (Fujifilm's "X-T1" reads alone).
    public let showsNameWithModel: Bool
    /// The RAW extensions only this make writes ("RAF", "NEF"): a file's make before its
    /// metadata is read.
    public let rawExtensions: Set<String>
    /// The model as the make names it, from a model or device name without the maker
    /// ("X-T1", "GFX 50S II", "D7200"); empty if it can't tell.
    public let normalize: @Sendable (String) -> String
    /// Whether a name without the maker is one of this make's bodies ("D7200", "X-T1").
    public let recognizes: @Sendable (String) -> Bool
    /// Known bodies.
    public let bodies: [Body]
    /// The sensor of a body not in `bodies`, by the make's naming (any X body is X-Trans).
    public let sensorFor: @Sendable (String) -> Sensor
    public let traits: CameraTraits
    /// Parses the make's Exif MakerNote bytes (`MakerNotes`).
    public let makerNotes: (@Sendable (Data) -> MakerNotes?)?
    /// What to set on the camera before plugging it in, for the Connect steps ("Set its USB mode
    /// to USB CARD READER…").
    public let usbSetup: String

    public init(id: String, displayName: String, names: [String], showsNameWithModel: Bool, rawExtensions: Set<String>,
                normalize: @escaping @Sendable (String) -> String, recognizes: @escaping @Sendable (String) -> Bool,
                bodies: [Body], sensorFor: @escaping @Sendable (String) -> Sensor, traits: CameraTraits,
                makerNotes: (@Sendable (Data) -> MakerNotes?)? = nil, usbSetup: String = "") {
        self.id = id
        self.displayName = displayName
        self.names = names
        self.showsNameWithModel = showsNameWithModel
        self.rawExtensions = rawExtensions
        self.normalize = normalize
        self.recognizes = recognizes
        self.bodies = bodies
        self.sensorFor = sensorFor
        self.traits = traits
        self.makerNotes = makerNotes
        self.usbSetup = usbSetup
    }

    /// The profile for a normalized model of this make.
    func profile(model: String) -> CameraProfile {
        let body = bodies.first { $0.model == model }
        return CameraProfile(make: self, model: body?.model ?? model, body: body,
                             sensor: body?.sensor ?? sensorFor(model))
    }
}

/// A camera body.
public final class Body: Sendable {
    /// As the make names it: "X-T1", "D7200".
    public let model: String
    public let sensor: Sensor
    public let traits: CameraTraits

    public init(_ model: String, sensor: Sensor, traits: CameraTraits = CameraTraits()) {
        self.model = model
        self.sensor = sensor
        self.traits = traits
    }
}

/// An image sensor: its colour filter pattern and size decide what the app can do with it.
public final class Sensor: Sendable {
    public enum Pattern: Sendable, Equatable {
        case xTrans
        case bayer
    }

    /// "x-trans-ii-16", "bayer".
    public let id: String
    public let pattern: Pattern
    /// Nil where the make doesn't say (a body only known by its family).
    public let megapixels: Double?
    public let traits: CameraTraits

    public init(id: String, pattern: Pattern, megapixels: Double? = nil, traits: CameraTraits = CameraTraits()) {
        self.id = id
        self.pattern = pattern
        self.megapixels = megapixels
        self.traits = traits
    }

    public var linearProcessing: LinearProcessing? { pattern == .xTrans ? .xTrans : nil }
}

/// The registry: every make the app knows, and how a file or device name resolves to one.
public enum Cameras {
    public static let makes: [Make] = [fujifilm, nikon]

    /// The profile for a make and model as files report them (EXIF Make "NIKON CORPORATION",
    /// Model "NIKON D7200"; a RAF's header: model only, "X-T1"), or a USB device name ("X-T1",
    /// "D7200"). `hint` is the make to assume when the names don't say (the file's container:
    /// a RAF is a Fujifilm).
    public static func profile(make: String?, model: String?, hint: Make? = nil) -> CameraProfile {
        let model = (model ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let upperMake = (make ?? "").uppercased(), upperModel = model.uppercased()
        let named = makes.first { m in m.names.contains { upperMake.hasPrefix($0) } }
            ?? makes.first { m in m.names.contains { upperModel.hasPrefix($0) } }
        // A Make the registry doesn't know is another maker's camera, whatever its model looks
        // like (a Hasselblad "X2D", a Leica "X2"). Only a bare name (a USB device, a RAF's
        // header) is placed by its shape, or by the file's container.
        var found = named
        if found == nil, upperMake.isEmpty { found = makes.first { $0.recognizes(upperModel) } ?? hint }
        guard let found else { return CameraProfile(make: nil, model: model, body: nil, sensor: nil) }
        return found.profile(model: found.normalize(model))
    }

    /// A camera named with its make, for Info: "Fujifilm X-T1", "Nikon D7200" from EXIF's
    /// "NIKON CORPORATION", "NIKON D7200"; a make the app doesn't know as the file says.
    public static func fullName(make: String?, model: String?) -> String {
        let p = profile(make: make, model: model)
        if let known = p.make, !p.model.isEmpty { return "\(known.displayName) \(p.model)" }
        return [make?.capitalized(with: nil), model].compactMap { $0 }.joined(separator: " ")
    }

    /// The profile of an image's ImageIO properties (TIFF Make and Model).
    public static func profile(properties: [String: Any], hint: Make? = nil) -> CameraProfile {
        let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        return profile(make: tiff?[kCGImagePropertyTIFFMake as String] as? String,
                       model: tiff?[kCGImagePropertyTIFFModel as String] as? String, hint: hint)
    }

    /// The profile of a file on disk, from its metadata (`properties`, if already read) and,
    /// where that doesn't say, its name.
    public static func profile(of url: URL, properties: [String: Any]? = nil) -> CameraProfile {
        profile(properties: properties ?? ImageLoading.properties(at: url), hint: make(forFileName: url.lastPathComponent))
    }

    /// The make whose RAW a file name is (DSCF1234.RAF: Fujifilm), if only one make writes it.
    public static func make(forFileName name: String) -> Make? {
        let ext = (name as NSString).pathExtension.uppercased()
        return makes.first { $0.rawExtensions.contains(ext) }
    }

    /// The makes the app imports, for the app's English text: "Fujifilm and Nikon".
    public static var makeNames: String {
        let names = makes.map(\.displayName)
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    /// Their RAW types, for text: "RAF or NEF".
    public static var rawTypes: String {
        let types = makes.flatMap { $0.rawExtensions.sorted() }
        guard types.count > 1 else { return types.first ?? "" }
        return types.dropLast().joined(separator: ", ") + " or " + types.last!
    }

    /// Each make's USB setting, for the Connect steps: "Fujifilm: set its USB mode to … Nikon:
    /// no USB setting needed."
    public static var usbSetup: String {
        makes.filter { !$0.usbSetup.isEmpty }.map { "\($0.displayName): \($0.usbSetup)" }.joined(separator: " ")
    }

    /// Drops a leading maker name ("FUJIFILM X-T1" → "X-T1") and spaces.
    static func dropping(_ names: [String], from model: String) -> String {
        var s = model.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        for name in names where s.hasPrefix(name) {
            s = String(s.dropFirst(name.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        return s
    }
}
