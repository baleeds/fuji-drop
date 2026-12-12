import Foundation

/// The Library's one selection: which keepers are selected and which is current, the same
/// whether the photos are shown as a grid (a tile per moment) or a gallery (a frame per keeper).
/// Clicks, ⌘A, paging and what an action works on are worked out here, and nowhere else, so every
/// view selects alike. A value: the app holds one and publishes it.
public struct LibrarySelection: Equatable, Sendable {
    /// How a click changes the selection: alone, ⌘ (add or take away), ⇧ (from the current one).
    public enum Extend: Sendable { case none, toggle, range }

    /// Every keeper shown, in time order, moment by moment.
    public private(set) var moments: [[String]] = []
    public private(set) var selected: Set<String> = []
    /// The one the gallery shows, the last clicked in the grid; ⇧-click extends from it.
    public private(set) var current: String?
    /// Whether a click takes a whole moment (the grid: a tile is a moment) or one keeper.
    public var byMoment = true

    private var order: [String] = []
    private var index: [String: Int] = [:]
    private var momentOf: [String: Int] = [:]

    public init(moments: [[String]] = [], byMoment: Bool = true) {
        self.byMoment = byMoment
        show(moments)
    }

    /// The keepers shown changed (a sync, another day): what's gone leaves the selection, and a
    /// current keeper that's gone gives way to the nearest one left, after it first.
    public mutating func show(_ moments: [[String]]) {
        let before = order, at = current.flatMap { index[$0] }
        self.moments = moments.filter { !$0.isEmpty }
        order = self.moments.flatMap { $0 }
        index = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        momentOf = Dictionary(self.moments.enumerated().flatMap { i, m in m.map { ($0, i) } }, uniquingKeysWith: { a, _ in a })
        selected = selected.filter { index[$0] != nil }
        if let c = current, index[c] == nil {
            current = at.flatMap { Self.nearest(to: $0, in: before) { index[$0] != nil } }
        }
    }

    /// The selected keepers, in time order.
    public var selectedInOrder: [String] { order.filter(selected.contains) }

    public func moment(of key: String) -> [String] { momentOf[key].map { moments[$0] } ?? [] }

    /// What a click on `key` takes.
    private func unit(_ key: String) -> [String] { byMoment ? moment(of: key) : [key] }

    /// A click on `key`. It becomes current unless ⌘ took it away.
    public mutating func click(_ key: String, _ extend: Extend = .none) {
        guard index[key] != nil else { return }
        let unit = unit(key)
        switch extend {
        case .none:
            selected = Set(unit)
            current = key
        case .toggle:
            if unit.allSatisfy(selected.contains) {
                selected.subtract(unit)
            } else {
                selected.formUnion(unit)
                current = key
            }
        case .range:
            guard let from = current.flatMap({ index[$0] }), let to = index[key] else { return click(key) }
            var lo = min(from, to), hi = max(from, to)
            if byMoment {
                // Whole moments at either end.
                lo = moment(of: order[lo]).first.flatMap { index[$0] } ?? lo
                hi = moment(of: order[hi]).last.flatMap { index[$0] } ?? hi
            }
            selected = Set(order[lo...hi])
            current = key
        }
    }

    /// `key` current, keeping the selection if it's in it, else selected alone (the gallery
    /// opened on a photo).
    public mutating func focus(_ key: String) {
        guard index[key] != nil else { return }
        if selected.contains(key) { current = key } else { click(key) }
    }

    /// Puts back a selection and current keeper kept from before (another day picked and back),
    /// as far as they're still shown.
    public mutating func restore(selected: Set<String>, current: String?) {
        self.selected = selected.filter { index[$0] != nil }
        self.current = current.flatMap { index[$0] == nil ? nil : $0 }
    }

    public mutating func selectAll() { selected = Set(order) }
    public mutating func selectNone() { selected = [] }

    /// Takes `keys` away (deleted), the current one giving way to the nearest left, after it first.
    public mutating func remove(_ keys: Set<String>) {
        selected.subtract(keys)
        if let c = current, keys.contains(c) {
            current = index[c].flatMap { Self.nearest(to: $0, in: order) { !keys.contains($0) } }
        }
    }

    /// Where ← → (‹ ›) go from the current one: the next moment's first keeper in the grid, the
    /// next keeper in the gallery. Nothing current: the first (or last).
    public func next(_ step: Int) -> String? {
        guard let current, let i = index[current] else { return step > 0 ? order.first : order.last }
        if byMoment, let m = momentOf[current] {
            return moments.indices.contains(m + step) ? moments[m + step].first : nil
        }
        return order.indices.contains(i + step) ? order[i + step] : nil
    }

    /// ← →: the next one, selected alone.
    public mutating func page(_ step: Int) {
        if let next = next(step) { click(next) }
    }

    /// What an action works on. From a menu opened on `clicked`: the selection if `clicked` is in
    /// it, else what a click on it would select. From the toolbar or a key: the selection, else
    /// the current one.
    public func actionKeys(clicked: String? = nil) -> [String] {
        if let clicked {
            return selected.contains(clicked) ? selectedInOrder : (index[clicked] == nil ? [] : unit(clicked))
        }
        if !selected.isEmpty { return selectedInOrder }
        return current.map { [$0] } ?? []
    }

    /// Whether the grid shows a moment as selected: any of its keepers is.
    public func isSelected(moment: [String]) -> Bool { moment.contains(where: selected.contains) }

    /// The item of `order` nearest `index` (after it first) that passes `test`.
    static func nearest(to index: Int, in order: [String], where test: (String) -> Bool) -> String? {
        for distance in 1..<max(order.count, 1) {
            for i in [index + distance, index - distance] where order.indices.contains(i) && test(order[i]) { return order[i] }
        }
        return nil
    }
}
