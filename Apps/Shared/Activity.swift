import CoreGraphics
import Foundation
import FujiDropKit

/// One piece of work's status, the same shape for every job on both apps: keeping picks,
/// exporting, a paste, a preset, Apply Auto, what Copy Edit copied. The iPhone draws it as a bar
/// at the bottom (`ActivityBar`), the Mac as an item in the Library's footer
/// (`ActivityFooterItem`). Each job says what it's doing; how it looks, and when the iPhone's
/// bar goes, is decided here and in those two views.
struct Activity: Equatable {
    enum Outcome: Equatable {
        case running
        /// Finished as asked (or stopped): nothing left to do but read it.
        case succeeded
        /// Finished, but some failed (or it can't go on).
        case failed
    }

    struct Progress: Equatable {
        var done: Int
        var total: Int
        /// When the item under way started and how long one usually takes: the bar fills
        /// through it by time, never past 90 % of it, rather than jumping as each finishes.
        var paced: Paced?

        struct Paced: Equatable {
            var started: Date
            var seconds: TimeInterval
        }
    }

    struct Action: Equatable {
        enum Role: Equatable {
            /// Stops the work under way.
            case stop
            /// Hides the line (and drops what it offered).
            case close
            /// Something to do with the result: Undo, Open, Retry, Share….
            case plain
        }

        var title: String
        var role: Role = .plain
        var perform: () -> Void

        static func == (a: Action, b: Action) -> Bool { a.title == b.title && a.role == b.role }

        static func stop(_ perform: @escaping () -> Void) -> Action { Action(title: "Stop", role: .stop, perform: perform) }
        static func close(_ perform: @escaping () -> Void) -> Action { Action(title: "Close", role: .close, perform: perform) }
    }

    enum Tone: Equatable { case neutral, success, warning }

    var title: String
    var outcome: Outcome
    var progress: Progress?
    /// A second line: what's happening now ("Getting the original · 40 %"), or a note.
    var detail: String?
    /// "2 failed", "2 not pasted", in orange.
    var failureSummary: String?
    /// Which ones failed and why.
    var failures: [String] = []
    /// The icon when there's no picture: the job's own while it runs, then how it went.
    var symbol: String
    var tone: Tone = .neutral
    /// The photo being worked on, on the iPhone's bar.
    var thumbnail: CGImage?
    /// A tooltip on the Mac, a hint for VoiceOver on the iPhone.
    var hint: String?
    var actions: [Action] = []
    /// Waiting on you (a permission, files to share): stays until dealt with, however it went.
    var waitsForYou = false

    /// How long the iPhone's bar stays once the job is done (`readingTime`); while it runs or
    /// waits on you, until it's dealt with. The Mac's footer keeps every line until it's closed.
    var hidesAfter: Duration? {
        guard outcome != .running, !waitsForYou else { return nil }
        let text = ([title, detail, failureSummary].compactMap { $0 } + failures.prefix(2)).joined(separator: " ")
        return Self.readingTime(text, longer: outcome == .failed || actions.contains { $0.role == .plain })
    }

    /// How long a finished job or a one-time message stays on the iPhone before it goes by
    /// itself: time to read it (about three words a second), never under 4 s, or 8 s when
    /// something went wrong or there's something to do with it (Undo, Open, Retry).
    static func readingTime(_ text: String, longer: Bool) -> Duration {
        .seconds(max(longer ? 8 : 4, Double(text.split(separator: " ").count) / 3))
    }

    var close: Action? { actions.first { $0.role == .close } }

    /// A finished job: failed when any did; its icon says how it went (a tick, a warning, or a
    /// stop), and "N failed" says how many, unless `failureSummary` words it otherwise.
    static func finished(_ title: String, failed: Bool? = nil, stopped: Bool = false, detail: String? = nil,
                         failureSummary: String? = nil, failures: [String] = [], hint: String? = nil,
                         waitsForYou: Bool = false, actions: [Action]) -> Activity {
        let outcome: Outcome = failed ?? !failures.isEmpty ? .failed : .succeeded
        let (symbol, tone): (String, Tone) = stopped ? ("stop.circle", .neutral)
            : outcome == .succeeded ? ("checkmark.circle.fill", .success) : ("exclamationmark.triangle.fill", .warning)
        return Activity(title: title, outcome: outcome, detail: detail,
                        failureSummary: failureSummary ?? (failures.isEmpty ? nil : "\(failures.count) failed"),
                        failures: failures, symbol: symbol, tone: tone, hint: hint, actions: actions, waitsForYou: waitsForYou)
    }
}

extension PasteModel {
    /// A shortcut for a hint: the Mac's keys; nothing on the iPhone.
    static func shortcut(_ keys: String) -> String {
        #if os(macOS)
        keys
        #else
        ""
        #endif
    }
}

// MARK: - The paste's lines

extension PasteModel {
    /// A paste, a preset or Apply Auto: under way with Stop, then what it did with Undo.
    func activity(_ p: PasteStatus.Progress) -> Activity {
        if case .running(let done, let total, _) = p.phase {
            return Activity(title: p.text, outcome: .running, progress: .init(done: done, total: total),
                            symbol: "doc.on.clipboard", actions: [.stop { [weak self] in self?.cancel() }])
        }
        let undo = p.isFinished && p.wrote && canUndo
        var actions: [Activity.Action] = undo ? [Activity.Action(title: "Undo") { [weak self] in self?.undo() }] : []
        actions.append(.close { [weak self] in self?.dismiss() })
        return .finished(p.text, stopped: p.phase == .stopped, failureSummary: p.failureText, failures: p.failures,
                         hint: undo ? "Undo takes it back on every photo" + Self.shortcut(" (⌘Z)") : nil, actions: actions)
    }

    /// What Copy Edit has: being read, then the photo it's from.
    func activity(_ copy: PasteStatus.Copy) -> Activity {
        switch copy {
        case .reading:
            return Activity(title: copy.text, outcome: .running, symbol: "doc.on.doc")
        case .copied(_, let hasAuto):
            return Activity(title: copy.text, outcome: .succeeded, symbol: "doc.on.doc",
                            hint: hasAuto ? "Choose What to Paste\(Self.shortcut(" (⌘V)")) or Paste Edit\(Self.shortcut(" (⇧⌘V)")) pastes it"
                                          : "It has no Auto to compare with, so it pastes as Fixed values",
                            actions: [.close { [weak self] in self?.status.copy = nil }])
        }
    }
}

// MARK: - Keeping picks

extension KeepQueue.Progress {
    /// Keeping picks, the same on both apps: "Keeping 3 of 12" with the photo and Stop; then
    /// what was kept, the failures with Retry, or (Photos) the permission it needs. Each app adds
    /// its own extras: `open` (Photos), `settings`.
    @MainActor
    func activity(_ queue: KeepQueue, toLibrary: Bool, open: Activity.Action? = nil,
                  settings: Activity.Action? = nil) -> Activity {
        let close = Activity.Action.close(queue.dismiss)
        let failures = self.failures.map { "\($0.id): \($0.reason)" }
        switch phase {
        case .saving:
            return Activity(title: "\(toLibrary ? "Keeping" : "Saving") \(position) of \(total)", outcome: .running,
                            progress: .init(done: done, total: total), symbol: "square.and.arrow.down",
                            thumbnail: current, actions: [.stop(queue.cancel)])
        case .done:
            let title = toLibrary ? (savedCount == 1 ? "Kept" : "Kept \(savedCount)")
                                  : (savedCount == 1 ? "Saved to Photos" : "Saved \(savedCount) to Photos")
            return .finished(title, actions: [open, close].compactMap { $0 })
        case .partial:
            return .finished("\(toLibrary ? "Kept" : "Saved") \(savedCount) of \(total)", failures: failures,
                             actions: [Activity.Action(title: "Retry", perform: queue.retryFailed), close])
        case .stopped:
            let retry = failures.isEmpty ? nil : Activity.Action(title: "Retry", perform: queue.retryFailed)
            return .finished("Stopped · \(toLibrary ? "kept" : "saved") \(savedCount) of \(total)", stopped: true,
                             failures: failures, actions: [retry, close].compactMap { $0 })
        case .blocked:
            // Into the library: it can't be reached (none set up, or gone); to Photos: no access.
            return .finished(toLibrary ? "Can't reach the Keepers Library" : "Allow Photos access to save", failed: true,
                             detail: toLibrary ? "Kept \(savedCount) of \(total). Try again once it's back."
                                               : "Keepers needs permission to add photos.",
                             waitsForYou: true,
                             actions: [settings, Activity.Action(title: "Try Again", perform: queue.resume), close].compactMap { $0 })
        }
    }
}
