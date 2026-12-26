import Foundation
import GRDB

/// One day of Shuffle (docs/SHUFFLE-PLAN.md): the photos offered that day, in order, and what
/// became of each. Synced like a preset (`SharedRecord.shuffleDay`): the newest `Stamp` wins,
/// and one from a newer app is shown but never written back.
public struct ShuffleDay: Codable, Equatable, Sendable, MergedRecord {
    public static let currentFormat = 1

    /// What became of a photo offered.
    public enum Outcome: String, Codable, Sendable {
        case offered, edited, skipped
    }

    /// Why a photo was skipped. Every skipped photo stays out of the pool, except one skipped
    /// for `notNow`, which comes back after `Shuffle.notNowDays`.
    public enum SkipReason: String, Codable, Sendable, CaseIterable {
        case notGood, duplicate, `private`, notNow

        public var title: String {
            switch self {
            case .notGood: "Not good enough"
            case .duplicate: "A duplicate"
            case .private: "Private"
            case .notNow: "Not now"
            }
        }
    }

    public struct Offer: Codable, Equatable, Sendable {
        public var key: String
        /// A photo edited before, to edit again on a new variant (the pool was empty).
        public var rematch: Bool
        public var outcome: Outcome
        public var skipReason: SkipReason?
        /// The variant Shuffle edits: chosen when the photo is first opened (`shuffleVariant`).
        public var variant: UUID?
        /// When the day was done (an edit saved to the photo on its day).
        public var edited: Date?

        public init(key: String, rematch: Bool) {
            self.key = key
            self.rematch = rematch
            outcome = .offered
        }
    }

    public var format = ShuffleDay.currentFormat
    /// "2026-12-26", in the calendar of the device that first offered it.
    public let day: String
    public var offers: [Offer]
    public var modified: Stamp
    /// From a newer app: shown, never changed or written back. Not stored.
    public private(set) var isReadOnly = false

    public init(day: String, offers: [Offer], modified: Stamp) {
        self.day = day
        self.offers = offers
        self.modified = modified
    }

    public var record: SharedRecord { .shuffleDay(day) }
    /// The photo offered now: the last one.
    public var current: Offer? { offers.last }
    public var isDone: Bool { offers.contains { $0.outcome == .edited } }

    /// A day is never deleted.
    var deleted: Bool { false }
    /// A done day beats one that isn't, so a device that hadn't synced can't undo an edit
    /// made on another (by skipping, or offering a photo of its own).
    var mergeRank: Int { isDone ? 1 : 0 }

    /// "2026-12-26".
    static func isDay(_ text: String) -> Bool { LibraryFolder.isDayFolder(text) }

    private enum CodingKeys: String, CodingKey { case format, day, offers, modified }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decodeIfPresent(Int.self, forKey: .format) ?? 1
        day = try c.decode(String.self, forKey: .day)
        modified = try c.decode(Stamp.self, forKey: .modified)
        isReadOnly = format > Self.currentFormat
        // A newer app's offers may not read here: the day is still known, just not what's in it.
        offers = (try? c.decode([Offer].self, forKey: .offers)) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        guard !isReadOnly else { throw LibraryError.readOnly }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(format, forKey: .format)
        try c.encode(day, forKey: .day)
        try c.encode(offers, forKey: .offers)
        try c.encode(modified, forKey: .modified)
    }
}

/// Shuffle today, for the card: the photo offered, which chance it is, and the streak.
public struct ShuffleToday: Equatable, Sendable {
    public var day: String
    /// The photo offered now; nil when there's nothing to offer (the pool and the rematches
    /// both empty). Such a day can't be done, so once it's over it breaks the streak.
    public var offer: ShuffleDay.Offer?
    /// 1 to `Shuffle.chances`.
    public var chance: Int
    public var canSkip: Bool
    public var isDone: Bool
    /// Days in a row done, up to today: today counts once it's done, and isn't missed until
    /// it's over.
    public var streak: Int
}

/// A day of Shuffle done: the photo and the variant its edit is on, for Past Shuffles.
public struct ShufflePast: Identifiable, Hashable, Sendable {
    /// "2026-12-26".
    public var day: String
    public var key: String
    public var variant: UUID
    /// Edited again, on a new variant: its before is the main variant.
    public var rematch: Bool
    /// When the edit was saved.
    public var edited: Date?

    public var id: String { day }
    public var ref: VariantRef { VariantRef(key: key, id: variant) }
    /// The day, at noon: for showing it.
    public var date: Date? { Shuffle.date(ofDay: day) }
}

/// Shuffle's rules (docs/SHUFFLE-PLAN.md, "Decisions").
public enum Shuffle {
    /// Photos a day offers: two skips, and the last can't be skipped.
    public static let chances = 3
    /// A photo skipped for "not now" comes back after this many days.
    public static let notNowDays = 90
    /// A rematch is a photo whose main variant was last edited at least this many days ago.
    public static let rematchDays = 365
    /// The pool's cutoffs (set after step 1's measurement, Dec 26).
    static let minimumAesthetics = 0.6
    static let maximumHighlightsClipped = 0.02
    static let maximumShadowsClipped = 0.05
    /// Photos taken within this many seconds of each other are one burst: only its best (by
    /// aesthetics) can be offered, and none once one of them is edited or offered. Tighter
    /// than culling's moments (`MomentGrouper.burstGap`, 3 s): the owner's cutoff after step 1.
    static let burstSeconds = 2.0

    /// "2026-12-26" for `date` in `calendar`.
    static func day(of date: Date, calendar: Calendar = .current) -> String {
        LibraryFolder.day(for: date, calendar: calendar)
    }

    /// `day` moved by `days` (negative for earlier).
    static func day(_ day: String, adding days: Int, calendar: Calendar = .current) -> String? {
        guard let date = date(ofDay: day, calendar: calendar),
              let moved = calendar.date(byAdding: .day, value: days, to: date) else { return nil }
        return Self.day(of: moved, calendar: calendar)
    }

    /// "2026-12-26" at noon in `calendar`.
    public static func date(ofDay day: String, calendar: Calendar = .current) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
    }

    /// `candidates` in the day's order: sorted, then shuffled by a generator seeded from the
    /// day, so every device with the same candidates gets the same order.
    static func order(_ candidates: [String], day: String) -> [String] {
        var generator = SeededGenerator(seed: day)
        return candidates.sorted().shuffled(using: &generator)
    }

    /// SplitMix64 seeded by FNV-1a of the text: the same numbers on every device and run
    /// (Swift's own hashing is seeded per process).
    struct SeededGenerator: RandomNumberGenerator {
        private var state: UInt64

        init(seed: String) {
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            for byte in seed.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
            state = hash
        }

        mutating func next() -> UInt64 {
            state &+= 0x9e37_79b9_7f4a_7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
            z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
            return z ^ (z >> 31)
        }
    }
}

// MARK: The pool

extension LibraryDatabase {
    /// A photo the quality gate lets through, edited or not (a burst with an edited photo in
    /// it is left out whole).
    struct ShuffleCandidate: Equatable {
        var key: String
        var captureDate: Double?
        var aesthetics: Double
        var isEdited: Bool
    }

    /// The photos that pass Shuffle's quality gate: a camera RAW (not a merge or a JPEG) with
    /// an index row that's good enough (`Shuffle`'s cutoffs), not a utility shot, and not in
    /// the softest quarter. Reads the catalog's records (`catalogEntry.item`) for the
    /// original's kind, so a photo kept since the last save waits for it.
    func shuffleCandidates() throws -> [ShuffleCandidate] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT p.key, p.captureDate, b.aesthetics, v.edit, b.previewPixels, b.sharpness FROM photo p
                JOIN variant v ON v.key = p.key AND v.isMain = 1
                JOIN best b ON b.key = p.key
                JOIN catalogEntry c ON c.key = p.key
                WHERE b.aesthetics >= ? AND b.highlightsClipped <= ? AND b.shadowsClipped <= ?
                  AND COALESCE(b.isUtility, 0) = 0
                  AND json_extract(CAST(c.item AS TEXT), '$.original.kind') NOT IN (?, ?)
                """, arguments: [Shuffle.minimumAesthetics, Shuffle.maximumHighlightsClipped, Shuffle.maximumShadowsClipped,
                                 Original.Kind.merged.rawValue, Original.Kind.jpeg.rawValue])
            let floors = try softestQuarter(db)
            return rows.compactMap { row in
                if let floor = (row[4] as Int?).flatMap({ floors[Self.previewSize($0)] }) {
                    guard let sharpness = row[5] as Double?, sharpness >= floor else { return nil }
                }
                return ShuffleCandidate(key: row[0], captureDate: row[1], aesthetics: row[2],
                                        isEdited: (row[3] as String) != LibraryListing.VariantEntry.Edit.unedited.rawValue)
            }
        }
    }

    /// Photos to rematch: a camera RAW whose main variant was edited and last changed before
    /// `before` (seconds since 1970).
    func shuffleRematches(before: Double) throws -> [String] {
        try pool.read { db in
            // `variant.change` is "<id>|<seconds>" (`VariantEntry.change(of:)`).
            try String.fetchAll(db, sql: """
                SELECT p.key FROM photo p
                JOIN variant v ON v.key = p.key AND v.isMain = 1
                JOIN catalogEntry c ON c.key = p.key
                WHERE v.edit != ? AND CAST(substr(v.change, instr(v.change, '|') + 1) AS REAL) < ?
                  AND json_extract(CAST(c.item AS TEXT), '$.original.kind') NOT IN (?, ?)
                """, arguments: [LibraryListing.VariantEntry.Edit.unedited.rawValue, before,
                                 Original.Kind.merged.rawValue, Original.Kind.jpeg.rawValue])
        }
    }
}

extension Shuffle {
    /// The pool: of each burst, its best photo, unless one of the burst is edited or was
    /// offered (`offered`).
    static func pool(_ candidates: [LibraryDatabase.ShuffleCandidate], offered: Set<String>) -> [String] {
        var grouper = MomentGrouper()
        grouper.burstGap = burstSeconds
        let dated = candidates.filter { $0.captureDate != nil }.sorted { $0.key < $1.key }
        let bursts = grouper.group(dated) { Date(timeIntervalSince1970: $0.captureDate ?? 0) }
            + candidates.filter { $0.captureDate == nil }.map { [$0] }
        return bursts.compactMap { burst in
            guard !burst.contains(where: { $0.isEdited || offered.contains($0.key) }) else { return nil }
            return burst.max { ($0.aesthetics, $1.key) < ($1.aesthetics, $0.key) }?.key
        }
    }
}

// MARK: The library

extension LightsmithLibrary {
    /// Today's Shuffle, offering the day's first photo if none is offered yet. A photo offered
    /// that has since left the library (deleted here or elsewhere) gives way to the next,
    /// without using up a chance.
    public func shuffleToday() async throws -> ShuffleToday {
        let today = Shuffle.day(of: now())
        if let day = shuffleDays[today]?.day {
            if let offer = day.current, offer.outcome == .offered, !day.isDone, !day.isReadOnly, !entries.contains(offer.key) {
                let earlier = Array(day.offers.dropLast())
                let next = try nextShuffleOffer(day: today, after: day.offers)
                try changeShuffleDay(today) { $0.offers = earlier + (next.map { [$0] } ?? []) }
                await flushOutbox()
            }
        } else if let offer = try nextShuffleOffer(day: today, after: []) {
            try storeShuffleDay(ShuffleDay(day: today, offers: [offer], modified: newStamp()))
            await flushOutbox()
        }
        return shuffleState(today)
    }

    /// Skips today's photo for `reason` and offers the next. Throws once it's the last chance,
    /// the day is done, or there's no other photo to offer.
    public func skipShuffle(_ reason: ShuffleDay.SkipReason) async throws -> ShuffleToday {
        let today = Shuffle.day(of: now())
        guard shuffleState(today).canSkip, let offers = shuffleDays[today]?.day.offers,
              let next = try nextShuffleOffer(day: today, after: offers) else { throw LibraryError.shuffleUnavailable }
        try changeShuffleDay(today) { day in
            day.offers[day.offers.count - 1].outcome = .skipped
            day.offers[day.offers.count - 1].skipReason = reason
            day.offers.append(next)
        }
        await flushOutbox()
        return shuffleState(today)
    }

    /// The variant to edit today's photo on: chosen the first time, then the same one. The
    /// main variant if it's still unedited; otherwise (a rematch, or a photo edited since it
    /// was offered) a new variant named for the day.
    public func shuffleVariant() async throws -> VariantRef {
        let today = Shuffle.day(of: now())
        guard let offer = shuffleDays[today]?.day.current, offer.outcome != .skipped else {
            throw LibraryError.shuffleUnavailable
        }
        let key = offer.key
        if let id = offer.variant, variant(id, of: key)?.deleted == false { return VariantRef(key: key, id: id) }
        let id: UUID
        if !offer.rematch, let main = mainVariant(of: key), main.isUnedited {
            id = main.id
        } else {
            let name = "Shuffle " + now().formatted(.dateTime.month(.abbreviated).day())
            id = try await createVariant(of: key, name: name, settings: EditSettings(), flush: false).id
        }
        try changeShuffleDay(today) { $0.offers[$0.offers.count - 1].variant = id }
        await flushOutbox()
        return VariantRef(key: key, id: id)
    }

    /// Every day of Shuffle done, newest first (today too, once it's done): its edit, while the
    /// photo and the variant are still in the library.
    public func shufflePast() -> [ShufflePast] {
        shuffleDays.values.compactMap { record -> ShufflePast? in
            let day = record.day
            guard let offer = day.offers.first(where: { $0.outcome == .edited }), let id = offer.variant,
                  variant(id, of: offer.key)?.deleted == false else { return nil }
            return ShufflePast(day: day.day, key: offer.key, variant: id, rematch: offer.rematch, edited: offer.edited)
        }
        .sorted { $0.day > $1.day }
    }

    /// A photo before its Shuffle edit, for the hold: the photo as it opens unedited, rendered
    /// from its original at preview size (a HEIC). Nil when the original isn't on this device.
    /// (A rematch's before is its earlier edit, the main variant's preview: not this.)
    public func shuffleBeforePicture(of key: String) async -> Data? {
        guard let original = await originalURL(of: key) else { return nil }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("ShuffleBefore-\(UUID().uuidString).heic")
        let preset = ExportPreset(longEdge: LibraryKeeping.previewPixels, format: .heic, includeLocation: false)
        return await Background.preview { () -> Data? in
            defer { try? FileManager.default.removeItem(at: out) }
            do {
                try RecipeRender.write(original: original, settings: nil, to: out, preset: preset, quality: 0.8)
                return try Data(contentsOf: out)
            } catch {
                return nil
            }
        }
    }

    /// An edit saved to a variant: if it's today's photo (on the variant Shuffle chose, once it
    /// has chosen one), the day is done.
    func shuffleEdited(_ variant: Variant, of key: String) {
        let today = Shuffle.day(of: now())
        guard let offer = shuffleDays[today]?.day.current, offer.key == key, offer.outcome == .offered,
              offer.variant.map({ $0 == variant.id }) ?? !offer.rematch else { return }
        let at = now()
        do {
            try changeShuffleDay(today) { day in
                let last = day.offers.count - 1
                day.offers[last].outcome = .edited
                day.offers[last].variant = variant.id
                day.offers[last].edited = at
            }
        } catch {
            Self.log.error("Shuffle day not stored: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Changes `day`'s record, stamps it and queues it for the store (the caller flushes).
    private func changeShuffleDay(_ day: String, _ change: (inout ShuffleDay) throws -> Void) throws {
        guard var record = shuffleDays[day]?.day, !record.offers.isEmpty else { throw LibraryError.shuffleUnavailable }
        guard !record.isReadOnly else { throw LibraryError.readOnly }
        try change(&record)
        record.modified = newStamp(replacing: record.modified)
        try storeShuffleDay(record)
    }

    /// The day's next photo after `offers`: the pool's next in the day's order, else a
    /// rematch, else nil.
    private func nextShuffleOffer(day: String, after offers: [ShuffleDay.Offer]) throws -> ShuffleDay.Offer? {
        let offered = shuffleOffered(before: day).union(offers.map(\.key))
        let pool = Shuffle.pool(try database.shuffleCandidates(), offered: offered)
        if let key = Shuffle.order(pool, day: day).first { return ShuffleDay.Offer(key: key, rematch: false) }
        // A photo edited through Shuffle can come back as a rematch; one skipped, or rematched
        // already, can't.
        let all = shuffleDays.values.flatMap(\.day.offers)
        let edited = Set(all.filter { !$0.rematch && $0.outcome == .edited }.map(\.key))
        let rematched = Set(all.filter(\.rematch).map(\.key))
        let kept = offered.subtracting(edited).union(rematched).union(offers.map(\.key))
        let before = now().addingTimeInterval(-Double(Shuffle.rematchDays) * 86400).timeIntervalSince1970
        let rematches = try database.shuffleRematches(before: before).filter { !kept.contains($0) }
        return Shuffle.order(rematches, day: day).first.map { ShuffleDay.Offer(key: $0, rematch: true) }
    }

    /// Every photo offered on the days before `day`, except one skipped for "not now" at least
    /// `Shuffle.notNowDays` ago (and not offered since).
    private func shuffleOffered(before day: String) -> Set<String> {
        let notNowEnd = Shuffle.day(day, adding: -Shuffle.notNowDays) ?? day
        var offered: Set<String> = []
        for (other, record) in shuffleDays where other < day {
            for offer in record.day.offers where !(offer.skipReason == .notNow && other <= notNowEnd) {
                offered.insert(offer.key)
            }
        }
        return offered
    }

    /// The card's state for `day` (today).
    private func shuffleState(_ day: String) -> ShuffleToday {
        let record = shuffleDays[day]?.day
        let offer = record?.current
        let isDone = record?.isDone ?? false
        let count = record?.offers.count ?? 0
        // Only when there's another photo to offer: a skip into nothing would leave the day
        // with no photo to edit.
        let canSkip = !(record?.isReadOnly ?? true) && !isDone && offer?.outcome == .offered && count < Shuffle.chances
            && (try? nextShuffleOffer(day: day, after: record?.offers ?? [])) != nil
        var streak = isDone ? 1 : 0
        var earlier = Shuffle.day(day, adding: -1)
        while let d = earlier, shuffleDays[d]?.day.isDone == true {
            streak += 1
            earlier = Shuffle.day(d, adding: -1)
        }
        return ShuffleToday(day: day, offer: offer?.outcome == .skipped ? nil : offer, chance: max(1, count),
                            canSkip: canSkip, isDone: isDone, streak: streak)
    }
}
