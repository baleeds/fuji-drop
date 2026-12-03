import SwiftUI
import UIKit

// Pieces shared by the import side and the Library: tiles and collages, labels and marks
// over photos, the check circles, and the viewers' action bar and header.

/// Small time + frame-count label laid over a photo.
struct PhotoLabel: View {
    let title: String
    var count: Int = 1
    /// e.g. "Bracket", "Burst" or "Merged".
    var badge: String?
    /// A symbol before the badge (a warning).
    var badgeSymbol: String?
    /// With the corner inset; false inside a `MarkStack`, which insets the stack.
    var padded = true

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
            if count > 1 {
                Image(systemName: "square.stack").imageScale(.small)
                Text("\(count)")
            }
            if let badge {
                Text("·")
                if let badgeSymbol {
                    Label(badge, systemImage: badgeSymbol)
                        .symbolRenderingMode(.multicolor)
                } else {
                    Text(badge)
                }
            }
        }
        .font(.caption.weight(.semibold).monospacedDigit())
        .infoCapsule()
        .padding(padded ? 10 : 0)
    }
}

extension OpenURLAction {
    /// Opens Keepers' page in the Settings app.
    func settings() { self(URL(string: UIApplication.openSettingsURLString)!) }
}

extension View {
    /// The dark capsule used for every label laid over a photo.
    func photoCapsule() -> some View {
        infoCapsule().padding(10)
    }

    /// `photoCapsule` without its outer padding, for capsules stacked together.
    func infoCapsule() -> some View {
        foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.black.opacity(0.5), in: Capsule())
    }
}

/// A round check over a photo: a white ring, filled when checked, with a tick or a count. The
/// look of both the keep circle (import) and the select circle (Library).
struct CheckBadge: View {
    let fill: Color
    let checked: Bool
    var count = 0
    var size: CGFloat = 28

    var body: some View {
        ZStack {
            Circle().fill(fill)
            Circle().strokeBorder(.white, lineWidth: size > 24 ? 2 : 1.5)
            if checked {
                if count > 1 {
                    Text("\(count)").font(.system(size: size * 0.43, weight: .bold).monospacedDigit())
                } else {
                    Image(systemName: "checkmark").font(.system(size: size * 0.43, weight: .bold))
                }
            }
        }
        .foregroundStyle(.white)
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(0.3), radius: 2)
    }
}

/// The Library's select circle (picking keepers to export), on day tiles and in the strip:
/// blue when picked, as in Photos. `count`: how many of a moment are picked.
struct SelectCheck: View {
    let selected: Bool
    var count = 0
    var size: CGFloat = 28

    var body: some View {
        CheckBadge(fill: selected ? .blue : .black.opacity(0.25), checked: selected, count: count, size: size)
            .sensoryFeedback(.selection, trigger: selected)
            .accessibilityHidden(true)
    }
}

/// One large photo and two small ones spread across a day, with its date over them. Used by
/// both sides: the card's days and the Library's.
struct DayCollage<Tile: View>: View {
    let title: String
    let subtitle: String
    /// Up to `DayCollageLayout.samples` photos, the large one first.
    let samples: [String]
    @ViewBuilder let tile: (String?) -> Tile

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 2) {
                tile(samples.first)
                    .frame(width: samples.count > 1 ? geo.size.width * 2 / 3 - 1 : geo.size.width)
                if samples.count > 1 {
                    VStack(spacing: 2) {
                        ForEach(samples.dropFirst(), id: \.self) { tile($0) }
                    }
                    .frame(width: geo.size.width / 3 - 1)
                }
            }
        }
        .frame(height: 280)
        .overlay(alignment: .bottom) {
            LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom)
                .frame(height: 90)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottomLeading) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title3.weight(.semibold))
                Text(subtitle).font(.caption)
            }
            .foregroundStyle(.white)
            .padding(14)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .contentShape(Rectangle())
    }
}

enum DayCollageLayout {
    /// Photos per collage (one large, two small).
    static let samples = 3
}

/// A moment as one full-width photo (both sides): its photo, cropped to at most 4:5 tall, with
/// its time, frame count and bracket, burst or merged label, and an icon when edited. The Camera feed lays
/// the save circle over it.
struct MomentTile<Photo: View>: View {
    /// The photo's width / height, if known.
    let aspect: CGFloat?
    let title: String
    let count: Int
    var badge: String?
    var badgeSymbol: String?
    var edited = false
    @ViewBuilder let photo: () -> Photo

    var body: some View {
        photo()
            .aspectRatio(min(max(aspect ?? 1.5, 0.8), 1.6), contentMode: .fit)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .bottomLeading) {
                PhotoLabel(title: title, count: count, badge: badge, badgeSymbol: badgeSymbol)
            }
            .overlay(alignment: .topTrailing) {
                if edited { EditedMark().padding(12) }
            }
            .contentShape(Rectangle())
    }
}

/// The small icon on a kept photo you've edited.
struct EditedMark: View {
    var body: some View {
        Image(systemName: "slider.horizontal.3")
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.6), radius: 2)
            .accessibilityLabel("Edited")
    }
}

/// A photo's main actions in a glass bar floating over its bottom edge, within thumb's reach
/// (the Library viewer and the import viewer).
struct PhotoActionBar<Content: View>: View {
    /// How much of the photo's bottom the bar covers, for marks that must stay clear of it.
    static var height: CGFloat { 76 }

    /// How far a photo's bottom marks rise to clear the bar, for a photo `fitted` (at fit zoom)
    /// centred in a page `pageHeight` tall: only what the bar covers.
    static func lift(fitted: CGSize, pageHeight: CGFloat, clearance: CGFloat = height) -> CGFloat {
        max(0, clearance - (pageHeight - fitted.height) / 2)
    }
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 0) { content() }
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .glassEffect(.regular.tint(.black.opacity(0.3)).interactive(), in: Capsule())
            .padding(.horizontal, 24)
            .padding(.bottom, 12)
            .environment(\.colorScheme, .dark)
    }
}

/// One action in a `PhotoActionBar`: a symbol over its name.
struct PhotoBarButton: View {
    let title: String
    let symbol: String
    /// What it does, for VoiceOver.
    var hint: String = ""
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: symbol).font(.title3)
                Text(title).font(.caption2)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(hint)
    }
}

/// "Dec 3, 2026" over "6:58 PM · 2 of 5", as Photos titles a photo.
struct PhotoHeader: View {
    let date: Date?
    let detail: String

    var body: some View {
        VStack(spacing: 0) {
            if let date { Text(date.formatted(date: .abbreviated, time: .omitted)).font(.headline) }
            Text(detail).font(date == nil ? .headline : .caption).foregroundStyle(date == nil ? .primary : .secondary)
        }
        .foregroundStyle(.white)
    }
}

extension View {
    /// A banner over a feed (camera connected, moving keepers, the store): a material card,
    /// full width, with the same insets everywhere.
    func bannerCard() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }
}

/// Capsules stacked in a corner of a photo (status, flaws, Edited), evenly spaced and inset.
struct MarkStack<Content: View>: View {
    var alignment: HorizontalAlignment = .leading
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: alignment, spacing: 6) { content() }
            .padding(10)
    }
}

/// A row of thumbnails under a viewer's photo, in sections (a moment's frames close together,
/// a gap between moments), kept centred on the one shown. The import filmstrip (one moment)
/// and the Library's day strip (the day, moment by moment) draw their own cells.
struct ThumbnailStrip<Item: View>: View {
    let sections: [[String]]
    let current: String
    /// A fixed height, or nil to be as tall as the items.
    var height: CGFloat?
    @ViewBuilder let item: (String) -> Item

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                if sections.count == 1, let only = sections.first {
                    // One section (a moment): lazy item by item, for long bursts.
                    LazyHStack(alignment: .center, spacing: 3) {
                        ForEach(only, id: \.self) { id in item(id).id(id) }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, height == nil ? 10 : 0)
                } else {
                    LazyHStack(alignment: .center, spacing: 12) {
                        ForEach(sections, id: \.first) { section in
                            HStack(alignment: .center, spacing: 3) {
                                ForEach(section, id: \.self) { id in item(id).id(id) }
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, height == nil ? 10 : 0)
                }
            }
            // A lazy stack fills whatever height it's offered: a fixed height, or as tall as
            // the items, so the photo above gets the rest of the screen and stays centred.
            .frame(height: height)
            .fixedSize(horizontal: false, vertical: height == nil)
            .onAppear { proxy.scrollTo(current, anchor: .center) }
            .onChange(of: current) { withAnimation { proxy.scrollTo(current, anchor: .center) } }
        }
        .background(.black)
    }
}
