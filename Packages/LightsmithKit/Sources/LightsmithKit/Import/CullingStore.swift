import Foundation

/// What the culling flow remembers across launches: picks, what's kept and where, the moment
/// grouping setting and which groups were merged. Behind a protocol so the coming library can
/// take over `saved` and `libraryPhotos` (they become records in the library folder) while the rest
/// stays on the device.
public protocol CullingStore: AnyObject {
    /// Selected frames, by `Shot.key`.
    var picks: Set<String> { get set }
    /// Kept frames: `Shot.key` → the keep destination's id (the library's key; old entries may hold a Photos asset id).
    var saved: [String: String] { get set }
    /// The `SaveFormat` each keep used, by `Shot.key`. Absent = RAF.
    var savedFormats: [String: String] { get set }
    /// Name, date and moment of each selection, by `Shot.key`.
    var libraryPhotos: [String: LibraryPhotoRecord] { get set }
    /// Settings › Moments.
    var grouper: MomentGrouper { get set }
    /// Groups merged at some point, by merge key.
    var merges: Set<String> { get set }
}

/// What culling remembers of a kept photo (`keepers.v1`).
public struct LibraryPhotoRecord: Codable, Equatable, Sendable {
    /// The camera's file name, e.g. DSCF3650 (or DSCF2729-merged for a merge).
    public var name: String
    /// When it was taken (the camera's clock).
    public var date: Date?
    /// The `Shot.key` of the first frame of the moment it was picked from.
    public var moment: String?

    public init(name: String, date: Date?, moment: String?) {
        self.name = name
        self.date = date
        self.moment = moment
    }
}

/// Where culling's lists lived until Dec 24: one UserDefaults key each. `DatabaseCullingStore`
/// takes them in once (and keeps the Moments setting here); also the format tests check.
public final class UserDefaultsCullingStore: CullingStore {
    public static let picksKey = "picks.v2"
    public static let savedKey = "saved.v1"
    public static let savedFormatsKey = "savedFormats.v1"
    public static let photosKey = "keepers.v1"
    public static let grouperKey = "grouping.v1"
    public static let mergesKey = "merges.v1"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var picks: Set<String> {
        get { Set(defaults.stringArray(forKey: Self.picksKey) ?? []) }
        set { defaults.set(Array(newValue), forKey: Self.picksKey) }
    }

    public var saved: [String: String] {
        get { (defaults.dictionary(forKey: Self.savedKey) as? [String: String]) ?? [:] }
        set { defaults.set(newValue, forKey: Self.savedKey) }
    }

    public var savedFormats: [String: String] {
        get { (defaults.dictionary(forKey: Self.savedFormatsKey) as? [String: String]) ?? [:] }
        set { defaults.set(newValue, forKey: Self.savedFormatsKey) }
    }

    public var libraryPhotos: [String: LibraryPhotoRecord] {
        get {
            defaults.data(forKey: Self.photosKey)
                .flatMap { try? JSONDecoder().decode([String: LibraryPhotoRecord].self, from: $0) } ?? [:]
        }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.photosKey) }
    }

    public var grouper: MomentGrouper {
        get {
            defaults.data(forKey: Self.grouperKey)
                .flatMap { try? JSONDecoder().decode(MomentGrouper.self, from: $0) } ?? MomentGrouper()
        }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.grouperKey) }
    }

    public var merges: Set<String> {
        get { Set(defaults.stringArray(forKey: Self.mergesKey) ?? []) }
        set { defaults.set(Array(newValue), forKey: Self.mergesKey) }
    }
}

/// Keeps everything in memory: for tests and previews.
public final class MemoryCullingStore: CullingStore {
    public var picks: Set<String> = []
    public var saved: [String: String] = [:]
    public var savedFormats: [String: String] = [:]
    public var libraryPhotos: [String: LibraryPhotoRecord] = [:]
    public var grouper = MomentGrouper()
    public var merges: Set<String> = []

    public init() {}
}
