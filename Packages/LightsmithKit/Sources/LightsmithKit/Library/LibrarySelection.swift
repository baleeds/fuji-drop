import Foundation

/// The Library's one selection: which keepers are selected and which is current, the same
/// whether the photos are shown as a grid or a gallery, on the Mac or the iPhone. Clicks and
/// taps, select all, paging and what an action works on are worked out here, and nowhere else,
/// so every view selects alike. A value: the app holds one and publishes it.
///
/// Keepers are in time order, one by one: the Library shows no moments (they're for culling).
public struct LibrarySelection: Equatable, Sendable {
    /// How a click changes the selection: alone, ⌘ or a tap in Select mode (add or take away),
    /// ⇧ (from the current one).
    public enum Extend: Sendable { case none, toggle, range }

    /// Every keeper shown, in time order.
    public private(set) var order: [String] = []
    public private(set) var selected: Set<String> = []
    /// The one the gallery shows, the last clicked in the grid; ⇧-click extends from it.
    public private(set) var current: String?

    private var index: [String: Int] = [:]

    public init(_ keys: [String] = []) {
        show(keys)
    }

    /// The keepers shown changed (a sync, another day): what's gone leaves the selection, and a
    /// current keeper that's gone gives way to the nearest one left, after it first.
    public mutating func show(_ keys: [String]) {
        guard keys != order else { return }
        let before = order, at = current.flatMap { index[$0] }
        order = keys
        index = Dictionary(keys.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        selected = selected.filter { index[$0] != nil }
        if let c = current, index[c] == nil {
            current = at.flatMap { Self.nearest(to: $0, in: before) { index[$0] != nil } }
        }
    }

    public func contains(_ key: String) -> Bool { index[key] != nil }

    /// The selected keepers, in time order.
    public var selectedInOrder: [String] { order.filter(selected.contains) }

    /// A click on `key`. It becomes current unless ⌘ took it away.
    public mutating func click(_ key: String, _ extend: Extend = .none) {
        guard index[key] != nil else { return }
        switch extend {
        case .none:
            selected = [key]
            current = key
        case .toggle:
            if selected.contains(key) {
                selected.remove(key)
            } else {
                selected.insert(key)
                current = key
            }
        case .range:
            guard let from = current.flatMap({ index[$0] }), let to = index[key] else { return click(key) }
            selected = Set(order[min(from, to)...max(from, to)])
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

    /// Nothing selected and nothing current (a click on the grid's background): actions from
    /// the toolbar or a key then work on nothing.
    public mutating func clear() {
        selected = []
        current = nil
    }

    /// Every keeper shown is selected (false when none are shown).
    public var allSelected: Bool { !order.isEmpty && selected.count == order.count }

    /// Select All, or Deselect All when all are selected.
    public mutating func toggleAll() { if allSelected { selectNone() } else { selectAll() } }

    /// Selects `key` too, leaving the rest (and the current one) as they are.
    public mutating func add(_ key: String) {
        if index[key] != nil { selected.insert(key) }
    }

    /// Takes `keys` away (deleted), the current one giving way to the nearest left, after it first.
    public mutating func remove(_ keys: Set<String>) {
        selected.subtract(keys)
        if let c = current, keys.contains(c) {
            current = index[c].flatMap { Self.nearest(to: $0, in: order) { !keys.contains($0) } }
        }
    }

    /// Where ← → (‹ ›) go from the current one. Nothing current: the first (or last).
    public func next(_ step: Int) -> String? {
        guard let current, let i = index[current] else { return step > 0 ? order.first : order.last }
        return order.indices.contains(i + step) ? order[i + step] : nil
    }

    /// ← →: the next one, selected alone.
    public mutating func page(_ step: Int) {
        if let next = next(step) { click(next) }
    }

    /// What an action works on. From a menu opened on `clicked`: the selection if `clicked` is in
    /// it, else `clicked` alone. From the toolbar or a key: the selection, else the current one.
    public func actionKeys(clicked: String? = nil) -> [String] {
        if let clicked {
            return selected.contains(clicked) ? selectedInOrder : (index[clicked] == nil ? [] : [clicked])
        }
        if !selected.isEmpty { return selectedInOrder }
        return current.map { [$0] } ?? []
    }

    /// The item of `order` nearest `index` (after it first) that passes `test`.
    static func nearest(to index: Int, in order: [String], where test: (String) -> Bool) -> String? {
        for distance in 1..<max(order.count, 1) {
            for i in [index + distance, index - distance] where order.indices.contains(i) && test(order[i]) { return order[i] }
        }
        return nil
    }
}
