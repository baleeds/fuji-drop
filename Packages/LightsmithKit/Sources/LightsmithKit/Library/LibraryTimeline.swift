import Foundation

/// The Library's scrubber (docs/LIBRARY-DATA-PLAN.md, step 5), the same on both apps: the days
/// shown, newest first, laid along a track by the length each takes in its scroll view, so the
/// handle and the scroll agree (busy months take more of the track, quiet years less). Built
/// from the layout level alone: each day's date, and its height as the app lays it out.
public struct LibraryTimeline: Equatable, Sendable {
    /// One day on the track: `start` and `length` are fractions of the whole (0 the top).
    public struct Section: Equatable, Sendable {
        public let id: String
        public let date: Date?
        public let start: Double
        public let length: Double
    }

    /// A year's label on the track, where its newest day starts.
    public struct Mark: Equatable, Sendable, Identifiable {
        public let year: Int
        public let position: Double
        public var id: Int { year }
    }

    public let sections: [Section]
    /// Where each year starts (its newest day), newest first.
    private let yearStarts: [Mark]

    /// `days` in the order shown, each with its height in the list (any unit).
    /// `calendar`: whose years label the track.
    public init(_ days: [(id: String, date: Date?, length: Double)], calendar: Calendar = .current) {
        let total = days.reduce(0) { $0 + max($1.length, 0) }
        var start = 0.0
        sections = days.map { day in
            let length = total > 0 ? max(day.length, 0) / total : 0
            defer { start += length }
            return Section(id: day.id, date: day.date, start: start, length: length)
        }
        yearStarts = Self.yearStarts(sections, calendar: calendar)
    }

    public init() {
        sections = []
        yearStarts = []
    }

    private static func yearStarts(_ sections: [Section], calendar: Calendar) -> [Mark] {
        var marks: [Mark] = []
        for section in sections {
            guard let date = section.date else { continue }
            let year = calendar.component(.year, from: date)
            if marks.last?.year != year { marks.append(Mark(year: year, position: section.start)) }
        }
        return marks
    }

    /// The day at `fraction` of the track (clamped to it); nil if there are none.
    public func section(at fraction: Double) -> Section? {
        guard !sections.isEmpty else { return nil }
        let f = min(max(fraction, 0), 1)
        // The last day starting at or before `f`.
        var low = 0, high = sections.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if sections[mid].start <= f { low = mid } else { high = mid - 1 }
        }
        return sections[low]
    }

    /// The year labels, newest first: each where its year's newest day starts, leaving out one
    /// closer than `spacing` (a fraction of the track) to the label above it.
    public func years(spacing: Double) -> [Mark] {
        var marks: [Mark] = []
        for mark in yearStarts where marks.last.map({ mark.position - $0.position >= spacing }) ?? true {
            marks.append(mark)
        }
        return marks
    }

    /// What the bubble says for a day: "March 2024", or "Undated".
    public static func title(of date: Date?) -> String {
        date?.formatted(.dateTime.month(.wide).year()) ?? "Undated"
    }
}
