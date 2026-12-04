import SwiftUI

/// A day in the sidebar as on the iPhone's home screen: one large photo and two small ones
/// spread across the day, with its date and a line under them. Used for the library's days and the
/// card's. Selected, it's outlined in the accent colour.
struct DayCollage<Tile: View>: View {
    let title: String
    let subtitle: String
    /// Photos spread across the day, the large one first (up to three are shown).
    let samples: [String]
    var selected = false
    var style = Style.sidebar
    @ViewBuilder let tile: (String?) -> Tile

    /// The sidebar's, or the card overview's (bigger).
    enum Style {
        case sidebar, overview
        var height: CGFloat { self == .sidebar ? 96 : 190 }
    }

    var body: some View {
        let large = style == .overview
        VStack(alignment: .leading, spacing: large ? 6 : 4) {
            pictures
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(large ? .title3.weight(.semibold) : .callout.weight(.semibold))
                Text(subtitle).font(large ? .callout : .caption).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .padding(.horizontal, 2)
        }
        .contentShape(Rectangle())
    }

    /// The photos: no text over them, so they're easy to read at a glance.
    private var pictures: some View {
        let shown = Array(samples.prefix(3)) // one large, two small
        return GeometryReader { geo in
            HStack(spacing: 2) {
                tile(shown.first)
                    .frame(width: shown.count > 1 ? geo.size.width * 2 / 3 - 1 : geo.size.width)
                if shown.count > 1 {
                    VStack(spacing: 2) {
                        ForEach(shown.dropFirst(), id: \.self) { tile($0) }
                    }
                    .frame(width: geo.size.width / 3 - 1)
                }
            }
        }
        .frame(height: style.height)
        .background(.quaternary)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 3)
        }
    }
}
