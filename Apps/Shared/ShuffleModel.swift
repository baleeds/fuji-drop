import Combine
import Foundation
import LightsmithKit

/// Shuffle's card state, for both apps (docs/SHUFFLE-PLAN.md): today's photo, the streak, and
/// the actions, over the kit's `LightsmithLibrary` Shuffle. Made by the card, so it lives only
/// while the card is open: it reloads when the library opens and when another device's day
/// syncs.
@MainActor
final class ShuffleModel: ObservableObject {
    @Published private(set) var today: ShuffleToday?
    @Published private(set) var loading = false
    @Published var error: String?
    /// The days done, newest first (`LightsmithLibrary.shufflePast`), for Past Shuffles.
    @Published private(set) var past: [ShufflePast] = []
    /// Photos before their Shuffle edit (`LightsmithLibrary.shuffleBeforePicture`), by key, as
    /// rendered: kept while the card is open, so a day's before is rendered once.
    @Published private(set) var befores: [String: Data] = [:]
    private var renderingBefores: Set<String> = []

    let session: LibrarySession
    private var watching: AnyCancellable?
    /// Goes up with each read or skip: a read that finishes after a later one is dropped.
    private var generation = 0

    init(session: LibrarySession) {
        self.session = session
        // (The revision's first value comes with the library's: one read, not two. A new day,
        // the card open over midnight, reads the new day's.)
        watching = session.$library.map { _ in () }
            .merge(with: session.$shuffleRevision.dropFirst().map { _ in () },
                   NotificationCenter.default.publisher(for: .NSCalendarDayChanged).map { _ in () })
            .sink { [weak self] in Task { await self?.load() } }
    }

    /// Today's Shuffle (offering its first photo if none is offered yet).
    func load() async {
        generation += 1
        let mine = generation
        loading = today == nil
        defer { if mine == generation { loading = false } }
        if let today = await run({ try await $0.shuffleToday() }), mine == generation { self.today = today }
        if let past = await session.library?.shufflePast(), mine == generation { self.past = past }
        // Once the day is done (the original is on the device then: the editor just had it).
        if let today, today.isDone, let offer = today.offer, !offer.rematch { await renderBefore(of: offer.key) }
    }

    /// Renders `key` as it opens unedited, for a done day's hold (`befores`), unless it's
    /// rendered or rendering; none when its original isn't on this device.
    func renderBefore(of key: String) async {
        guard befores[key] == nil, !renderingBefores.contains(key), let library = session.library else { return }
        renderingBefores.insert(key)
        defer { renderingBefores.remove(key) }
        befores[key] = await library.shuffleBeforePicture(of: key)
    }

    func skip(_ reason: ShuffleDay.SkipReason) async {
        generation += 1
        let mine = generation
        if let today = await run({ try await $0.skipShuffle(reason) }), mine == generation { self.today = today }
    }

    /// The variant to edit today's photo on (chosen, or made, the first time).
    func variantToEdit() async -> VariantRef? {
        await run { try await $0.shuffleVariant() }
    }

    /// `operation` on the open library; a failure is shown (`error`).
    private func run<T>(_ operation: (LightsmithLibrary) async throws -> T) async -> T? {
        guard let library = session.library else { return nil }
        do {
            return try await operation(library)
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    /// The line over the photo.
    static func caption(_ today: ShuffleToday) -> String {
        if today.isDone { return "Done for today. Come back tomorrow for the next one." }
        if today.offer?.rematch == true { return "A rematch: you edited this over a year ago. Edit it fresh, on a new variant." }
        if today.chance == Shuffle.chances { return "Last chance today: this one can't be skipped." }
        return "Today's photo, \(today.chance) of \(Shuffle.chances). Edit it today to keep your streak."
    }

    /// "Today", "Yesterday", "Tue, Dec 22".
    nonisolated static func dayText(_ past: ShufflePast) -> String {
        guard let date = past.date else { return past.day }
        if Calendar.current.isDateInToday(date) { return "Today" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }

    /// "3 days", "1 day".
    static func streakText(_ days: Int) -> String { days == 1 ? "1 day" : "\(days) days" }
}
