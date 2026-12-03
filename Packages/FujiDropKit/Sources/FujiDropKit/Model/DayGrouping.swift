import Foundation

/// Shots from one calendar day (or the shots with no date).
public struct DayGroup<T> {
    /// Start of the day, or nil for undated shots.
    public var day: Date?
    public var items: [T]
    /// A few items spread across the day, for its collage (`days`).
    public var samples: [T] = []

    /// Stable id for navigation: the day's start as seconds, or "undated".
    public var id: String { day.map { String(Int($0.timeIntervalSince1970)) } ?? "undated" }
}

public enum DayGrouping {
    /// Groups items by calendar day, newest day first; undated items go last.
    public static func group<T>(
        _ items: [T],
        date: (T) -> Date?,
        calendar: Calendar = .current
    ) -> [DayGroup<T>] {
        var byDay: [Date: [T]] = [:]
        var undated: [T] = []
        for item in items {
            if let d = date(item) {
                byDay[calendar.startOfDay(for: d), default: []].append(item)
            } else {
                undated.append(item)
            }
        }
        var groups = byDay.keys.sorted(by: >).map { DayGroup(day: $0, items: byDay[$0]!) }
        if !undated.isEmpty { groups.append(DayGroup(day: nil, items: undated)) }
        return groups
    }
}

extension DayGrouping {
    /// Days as both feeds show them (a card's shots, the Library's keepers): grouped by day,
    /// newest first, each day's items in time order with ties broken by `id` (so a burst with
    /// one time always comes out the same), and `samples` of them spread across the day.
    public static func days<T>(
        _ items: [T],
        date: (T) -> Date?,
        id: (T) -> String,
        samples: Int,
        calendar: Calendar = .current
    ) -> [DayGroup<T>] {
        group(items, date: date, calendar: calendar).map { group in
            var day = group
            day.items = group.items.sorted { (date($0) ?? .distantPast, id($0)) < (date($1) ?? .distantPast, id($1)) }
            day.samples = TimeSampling.spread(day.items, count: samples, date: date)
            return day
        }
    }

    /// A day's heading: "Friday, Nov 28", with the year when it isn't this year.
    public static func title(_ day: Date?, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let day else { return "Undated" }
        let style = Date.FormatStyle.dateTime.weekday(.wide).month(.abbreviated).day()
        return calendar.isDate(day, equalTo: now, toGranularity: .year)
            ? day.formatted(style) : day.formatted(style.year())
    }

    /// "9:12 AM – 5:40 PM", or one time when they're the same; nil without dates.
    public static func timeSpan(_ dates: [Date]) -> String? {
        guard let first = dates.min(), let last = dates.max() else { return nil }
        let a = first.formatted(date: .omitted, time: .shortened)
        let b = last.formatted(date: .omitted, time: .shortened)
        return a == b ? a : "\(a) – \(b)"
    }
}
