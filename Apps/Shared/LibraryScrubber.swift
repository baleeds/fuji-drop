import LightsmithKit
import SwiftUI

extension View {
    /// The Library's scrubber over this scroll view (docs/LIBRARY-DATA-PLAN.md, step 5): a track
    /// on the right edge whose handle follows the scroll, with year labels along it and the
    /// month in a bubble while it's dragged. `timeline`: the days as the list lays them out.
    /// `jump`: scrolls the list to a day (`LibraryTimeline.Section.id`). `persistent`: always
    /// there, in place of the scroll bar (the Mac), rather than only while scrolling.
    func libraryScrubber(_ timeline: LibraryTimeline, persistent: Bool, jump: @escaping (String) -> Void) -> some View {
        modifier(LibraryScrubber(timeline: timeline, persistent: persistent, jump: jump))
    }
}

private struct LibraryScrubber: ViewModifier {
    let timeline: LibraryTimeline
    let persistent: Bool
    let jump: (String) -> Void

    /// How far down the list is scrolled, 0 to 1: where the handle is drawn.
    @State private var scrolled = 0.0
    /// The same, kept up to date while the handle is dragged, for when it's let go.
    @State private var actual = 0.0
    /// The scroll's range over the content's height: a handle position times this is a place
    /// in the content, which is what the timeline's fractions are of.
    @State private var scale = 1.0
    /// The list is long enough to want it: several screens.
    @State private var long = false
    /// Scrolling or dragged, and until it fades a moment after.
    @State private var lingering = false
    @State private var fade: Task<Void, Never>?
    /// Where the handle is held, 0 to 1, while it's dragged.
    @State private var dragged: Double?
    /// The day there (the list was moved to it).
    @State private var held: LibraryTimeline.Section?
    @State private var hovering = false
    /// Scrolled quickly enough that it's likely looking for a place: the years and the month
    /// show, as they do while dragged, so it's seen the handle can be dragged. Until it fades.
    @State private var fast = false
    /// Moved by the user (not a jump, such as restoring the place): only then is it measured.
    @State private var scrolling = false
    /// The last offset the speed was measured from, and when.
    @State private var sample: (offset: CGFloat, time: ContinuousClock.Instant)?

    private static let handleHeight: CGFloat = 40
    /// Year labels closer than this to the one above are left out.
    private static let labelSpacing: CGFloat = 22
    /// Screens a second that count as scrolling fast.
    private static let fastSpeed: CGFloat = 2

    private struct Scroll: Equatable {
        var fraction: Double
        var scale: Double
        var long: Bool
        var offset: CGFloat
        var screen: CGFloat
    }

    func body(content: Content) -> some View {
        content
            .scrollIndicators(long ? .hidden : .automatic)
            .onScrollGeometryChange(for: Scroll.self) { geo in
                let top = geo.contentInsets.top
                let range = geo.contentSize.height + top + geo.contentInsets.bottom - geo.containerSize.height
                return Scroll(fraction: range > 0 ? min(max((geo.contentOffset.y + top) / range, 0), 1) : 0,
                              scale: range > 0 && geo.contentSize.height > 0 ? range / geo.contentSize.height : 1,
                              long: geo.contentSize.height > geo.containerSize.height * 3,
                              offset: geo.contentOffset.y,
                              screen: geo.containerSize.height)
            } action: { _, scroll in
                actual = scroll.fraction
                if dragged == nil { scrolled = scroll.fraction }
                if scale != scroll.scale { scale = scroll.scale }
                if long != scroll.long { long = scroll.long }
                measureSpeed(scroll)
            }
            .onScrollPhaseChange { _, phase in
                scrolling = phase.isScrolling
                if phase.isScrolling { show() } else { sample = nil; hideLater() }
            }
            .overlay(alignment: .trailing) {
                if long, !timeline.sections.isEmpty { track }
            }
    }

    private var visible: Bool { persistent || lingering || dragged != nil }

    /// The month beside the handle: where it's held, or where the list is while scrolling fast.
    private var month: String? {
        if dragged != nil { return LibraryTimeline.title(of: held?.date) }
        guard fast else { return nil }
        return LibraryTimeline.title(of: timeline.section(at: scrolled * scale)?.date)
    }

    private var showsYears: Bool { dragged != nil || fast || (persistent && hovering) }

    private var track: some View {
        GeometryReader { geo in
            let height = geo.size.height
            let travel = max(height - Self.handleHeight, 1)
            let position = dragged ?? scrolled
            ZStack(alignment: .topTrailing) {
                if showsYears {
                    ForEach(timeline.years(spacing: Double(Self.labelSpacing / travel) * scale)) { mark in
                        Text(String(mark.year))
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .glassEffect(in: .capsule)
                            .fixedSize()
                            .offset(x: -22, y: min(mark.position / scale, 1) * travel + Self.handleHeight / 2 - 8)
                            .allowsHitTesting(false)
                    }
                }
                Capsule()
                    .fill(.secondary)
                    .frame(width: dragged != nil ? 8 : 5, height: Self.handleHeight)
                    .padding(.trailing, 4)
                    .offset(y: position * travel)
                    .shadow(radius: 1)
                if let month {
                    Text(month)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .glassEffect(in: .capsule)
                        .fixedSize()
                        .offset(x: -64, y: position * travel + Self.handleHeight / 2 - 14)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: height, alignment: .topTrailing)
            // On the iPhone only the handle takes a touch, so the cards' edges beside the
            // track still open their days; on the Mac the whole track, which is the scroll bar.
            .contentShape(persistent || dragged != nil ? AnyShape(Rectangle())
                          : AnyShape(HandleBand(top: position * travel - 12, height: Self.handleHeight + 24)))
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { drag in
                    let fraction = min(max((drag.location.y - Self.handleHeight / 2) / travel, 0), 1)
                    // The list is moved by the handle now: a speed from before isn't measured
                    // across the jump once it's let go.
                    if dragged == nil { show(); sample = nil }
                    dragged = fraction
                    // The list follows, a day at a time.
                    if let section = timeline.section(at: fraction * scale), section.id != held?.id {
                        held = section
                        jump(section.id)
                    }
                }
                .onEnded { _ in
                    // Where the list ended up, not where the handle was let go.
                    scrolled = actual
                    dragged = nil
                    held = nil
                    hideLater()
                })
        }
        // On the Mac, within the grid's margin, so clicks on the photos beside it still land.
        .frame(width: persistent ? 20 : 28)
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .animation(.easeOut(duration: 0.25), value: visible)
        .animation(.easeOut(duration: 0.2), value: showsYears)
        .onHover { hovering = $0 }
        .sensoryFeedback(.selection, trigger: held.map { LibraryTimeline.title(of: $0.date) })
    }

    private func show() {
        fade?.cancel()
        lingering = true
    }

    /// Fades a moment after scrolling or dragging stops.
    private func hideLater() {
        fade?.cancel()
        fade = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            lingering = false
            fast = false
        }
    }

    /// Turns on `fast` when the list moves more than `fastSpeed` screens a second, measured
    /// over a tenth of a second or more. Only while the user scrolls: not while dragged (the
    /// handle is moving the list) or when it jumps.
    private func measureSpeed(_ scroll: Scroll) {
        guard scrolling, dragged == nil, !fast, scroll.screen > 0 else { return }
        let now = ContinuousClock.now
        guard let sample else { self.sample = (scroll.offset, now); return }
        let elapsed = (now - sample.time) / .seconds(1)
        guard elapsed >= 0.1 else { return }
        if abs(scroll.offset - sample.offset) / scroll.screen / elapsed > Self.fastSpeed {
            fast = true
            show()
        }
        self.sample = (scroll.offset, now)
    }
}

/// The band of the track around its handle.
private struct HandleBand: Shape {
    let top: CGFloat
    let height: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: 0, y: top, width: rect.width, height: height))
    }
}
