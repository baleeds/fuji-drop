import FujiDropKit
import SwiftUI

/// A variant's export state, as the Library marks it everywhere: ✓ exported, an orange ●
/// changed since export, nothing if never exported.
struct ExportMark: View {
    let state: ExportState

    var body: some View {
        switch state {
        case .exported: Text("✓").help("Exported")
        case .changedSinceExport: Text("●").foregroundStyle(.orange).help("Changed since export")
        case .never: EmptyView()
        }
    }
}

/// The small capsule marks on pictures (a stack count, an export state). `compact`: the film
/// strip's smaller cells.
struct Badge: ViewModifier {
    var compact = false

    func body(content: Content) -> some View {
        content
            .font(compact ? .system(size: 9, weight: .bold) : .caption.weight(.semibold))
            .padding(.horizontal, compact ? 3 : 6).padding(.vertical, compact ? 1 : 3)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(compact ? 3 : 5)
    }
}

/// A stack count: an image and a text side by side. (A symbol inside a Text made the Library's
/// lazy grid rebuild the tile without end, until the stack overflowed.)
struct StackCount: View {
    let count: Int
    var compact = false

    var body: some View {
        HStack(spacing: compact ? 2 : 3) {
            Image(systemName: "square.stack")
            Text("\(count)")
        }
        .modifier(Badge(compact: compact))
    }
}
