import AppKit
import FujiDropKit
import SwiftUI

/// Culling one moment at a time (docs/DESKTOP-PLAN.md › Import and culling): the frame on
/// screen large (a moment opens on its best frame), the moment's frames below with their
/// scores and flaw tips, and every decision one key:
///
/// ↵ keep the frame on screen and go to the next moment · Space keep or unkeep it ·
/// 1–9 show that frame · ← → previous / next moment · F Faces · C compare · M merge ·
/// ⌫ skip the moment.
struct CullView: View {
    @ObservedObject var model: CullingModel
    /// The day's moments, and the one on screen.
    @State private var momentIndex = 0
    @State private var shown: String?
    @State private var showFaces = false
    @State private var comparing: Compare?
    @State private var confirmMerge: [String]?
    @FocusState private var focused: Bool

    struct Compare: Equatable {
        var left: String
        var right: String
    }

    private var moments: [[String]] { model.moments }
    private var moment: [String] { moments.indices.contains(momentIndex) ? model.liveMoment(moments[momentIndex]) : [] }

    var body: some View {
        // Worked out once per redraw and handed down.
        let moment = self.moment
        let ranking = model.ranking(of: moment)
        VStack(spacing: 0) {
            header(moment)
            Divider()
            if moments.isEmpty {
                ProgressView(model.order.isEmpty ? "" : "Reading previews · \(model.dayProcessed) of \(model.order.count)")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let comparing {
                CompareView(model: model, compare: comparing, ranking: ranking,
                            keep: keep, swapRight: swapRight, close: { self.comparing = nil })
            } else {
                frameView(ranking)
                if showFaces {
                    FacesPanel(model: model, ids: moment, rows: model.faceRows(moment), shown: shown, select: { shown = $0 })
                }
                Divider()
                MomentStrip(model: model, ids: moment, shown: shown, ranking: ranking, select: { shown = $0 })
            }
            Divider()
            keyHints
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true; showMoment(0) }
        .onChange(of: model.selectedDayID) { showMoment(0) }
        // Moments regroup as previews arrive: keep the frame on screen if it's still there.
        .onChange(of: moments) {
            if let shown, let i = moments.firstIndex(where: { $0.contains(shown) }) { momentIndex = i } else { showMoment(momentIndex) }
        }
        // A moment's best frame is known once it's scored: open on it, unless one was picked.
        .onChange(of: ranking?.suggested) { if let best = ranking?.suggested, !moment.contains(where: model.isSelected) { shown = best } }
        .onKeyPress(phases: .down) { press in
            comparing.map { handleCompare(press, $0) } ?? handleFrame(press)
        }
        .confirmationDialog("Merge \(confirmMerge?.count ?? 0) frames?", isPresented: Binding(
            get: { confirmMerge != nil }, set: { if !$0 { confirmMerge = nil } }), presenting: confirmMerge) { group in
            Button("Merge") { model.merge(group) }
        } message: { _ in
            Text("A bracket becomes one HDR frame, a burst one cleaner frame. The merged frame joins the moment; keep it like any other.")
        }
    }

    // MARK: Parts

    private func header(_ moment: [String]) -> some View {
        HStack(spacing: 14) {
            if !moments.isEmpty {
                Text("Moment \(min(momentIndex + 1, moments.count)) of \(moments.count)").fontWeight(.semibold)
                Text(model.timeLabel(of: moment)).foregroundStyle(.secondary)
                if moment.count > 1 {
                    Text(model.bracketLabel(of: moment) ?? "burst of \(moment.count)").foregroundStyle(.secondary)
                }
                switch mergeState {
                case .running(let stage)?: Label(stage, systemImage: "square.stack.3d.down.right").foregroundStyle(.secondary)
                case .failed(let reason)?: Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                case nil: EmptyView()
                }
            }
            Spacer()
            let copy = model.dayCopy
            if copy.total > 0, !copy.isFinished {
                Label("Copying RAFs \(copy.copied) of \(copy.total)", systemImage: "arrow.down.circle")
                    .foregroundStyle(.secondary)
                    .help("The day's RAFs come off the card while you cull, the moment on screen first. Culling never waits for them.")
            }
            if copy.failed > 0 {
                Label("\(copy.failed) RAF\(copy.failed == 1 ? "" : "s") couldn't be copied", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .help("They couldn't be read from the card. Keeping one tries again.")
            }
            let kept = model.selected(in: model.order).count
            Text("Kept \(kept) of \(model.order.count)").monospacedDigit()
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func frameView(_ ranking: CullingModel.Ranking?) -> some View {
        let shot = shown.flatMap { model.shots[$0] }
        return ShotImage(shot: shot, pixels: 1920)
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                if let shown, model.isSelected(shown) {
                    Label(model.isSaved(shown) ? "Kept" : "Keeping…", systemImage: "checkmark.circle.fill")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.green.opacity(0.85), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(16)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let shown, let flaws = ranking?.breakdowns[shown]?.flaws, !flaws.isEmpty {
                    Text(flaws.map(\.title).joined(separator: " · "))
                        .modifier(Badge())
                        .padding(11)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { if let shown { model.toggleSelection(shown) } }
    }

    private var keyHints: some View {
        HStack(spacing: 14) {
            hint("↵", "keep + next")
            hint("Space", "keep")
            hint("1–9", "frame")
            hint("← →", "moment")
            hint("F", showFaces ? "hide faces" : "faces")
            hint("C", "compare")
            if group != nil { hint("M", "merge") }
            hint("⌫", "skip")
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private func hint(_ key: String, _ action: String) -> some View {
        HStack(spacing: 4) {
            Text(key).fontWeight(.semibold).padding(.horizontal, 5).padding(.vertical, 1)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
            Text(action)
        }
    }

    // MARK: Moving and keeping

    private var group: [String]? { shown.flatMap { model.group(of: $0) } }

    private var mergeState: CullingModel.MergeState? {
        guard let group else { return nil }
        return model.merging[model.mergeKey(group)]
    }

    /// Opens moment `i` on its frame to show: one already kept, else the best, else the
    /// middle one. The model scores it first, and copies it and the next three first.
    private func showMoment(_ i: Int) {
        guard !moments.isEmpty else { momentIndex = 0; shown = nil; return }
        momentIndex = min(max(i, 0), moments.count - 1)
        let ids = moment
        shown = model.hero(of: ids)
        comparing = nil
        model.focus(on: ids, next: Array(moments[(momentIndex + 1)..<min(momentIndex + 4, moments.count)]))
    }

    /// Keeps `id`, adding to any already kept in the moment (never unkeeps).
    private func keep(_ id: String) {
        if !model.isSelected(id) { model.toggleSelection(id) }
    }

    /// Compare's ← →: the right-hand frame becomes the previous or next other frame.
    private func swapRight(_ step: Int) {
        guard var c = comparing else { return }
        let others = moment.filter { $0 != c.left }
        guard let i = others.firstIndex(of: c.right) else { return }
        c.right = others[(i + step + others.count) % others.count]
        comparing = c
    }

    /// Compare's keys: Space keeps the left, ⇧Space the right, ↵ keeps the left and moves on,
    /// ← → change the right frame, Esc or C closes.
    private func handleCompare(_ press: KeyPress, _ c: Compare) -> KeyPress.Result {
        switch press.key {
        case .escape: comparing = nil
        case .return: keep(c.left); showMoment(momentIndex + 1)
        case .space: keep(press.modifiers.contains(.shift) ? c.right : c.left)
        case .leftArrow: swapRight(-1)
        case .rightArrow: swapRight(1)
        default:
            guard press.characters == "c" else { return .ignored }
            comparing = nil
        }
        return .handled
    }

    /// The frame view's keys (see the type's notes).
    private func handleFrame(_ press: KeyPress) -> KeyPress.Result {
        guard let shown else { return .ignored }
        switch press.key {
        case .return: keep(shown); showMoment(momentIndex + 1)
        case .space: model.toggleSelection(shown)
        case .leftArrow: showMoment(momentIndex - 1)
        case .rightArrow, .delete, .deleteForward: showMoment(momentIndex + 1)
        default:
            switch press.characters.lowercased() {
            case "f": showFaces.toggle()
            case "c":
                if let right = model.challenger(for: shown, in: moment, ranking: model.ranking(of: moment)) {
                    comparing = Compare(left: shown, right: right)
                }
            case "m": if let group, !model.isMerged(group) { confirmMerge = group }
            case let c where c.count == 1 && ("1"..."9").contains(c):
                let n = Int(c)! - 1
                if moment.indices.contains(n) { self.shown = moment[n] }
            default: return .ignored
            }
        }
        return .handled
    }
}

/// The moment's frames, numbered for 1–9, each with its score and any flaw, the best one
/// starred and kept ones ticked. Click shows a frame; double-click keeps it.
private struct MomentStrip: View {
    @ObservedObject var model: CullingModel
    let ids: [String]
    let shown: String?
    let ranking: CullingModel.Ranking?
    let select: (String) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 8) {
                ForEach(Array(ids.enumerated()), id: \.element) { index, id in
                    let breakdown = ranking?.breakdowns[id]
                    VStack(spacing: 4) {
                        ShotImage(shot: model.shots[id], pixels: 400, contentMode: .fill)
                            .frame(width: 132, height: 88)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                            .overlay {
                                RoundedRectangle(cornerRadius: 6)
                                    .strokeBorder(id == shown ? Color.accentColor : .clear, lineWidth: 3)
                                    .padding(-2)
                            }
                            .overlay(alignment: .topLeading) {
                                Text("\(index + 1)").monospacedDigit().modifier(Badge(compact: true))
                            }
                            .overlay(alignment: .topTrailing) {
                                if model.isSelected(id) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, model.isSaved(id) ? .green : .blue)
                                        .font(.title3).padding(4)
                                }
                            }
                            .overlay(alignment: .bottom) {
                                if let flaw = breakdown?.flaws.first {
                                    Text(flaw.title).modifier(Badge(compact: true))
                                }
                            }
                        HStack(spacing: 3) {
                            ScoreLabel(breakdown: breakdown, best: ranking?.suggested == id, flaws: false)
                            if model.shots[id]?.isMerged == true { Text("merged") }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if NSApp.currentEvent?.clickCount == 2 { model.toggleSelection(id) } else { select(id) }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(height: 132)
    }
}

/// Faces (F): each person's face in every frame, one row per person, in the strip's columns,
/// so the frame where everyone looks good stands out. Closed eyes are outlined in orange.
private struct FacesPanel: View {
    @ObservedObject var model: CullingModel
    let ids: [String]
    /// `CullingModel.faceRows(ids)`: one row per person, a column per frame.
    let rows: [[FaceBox?]]
    let shown: String?
    let select: (String) -> Void

    var body: some View {
        Group {
            if rows.isEmpty {
                Text(ids.contains { model.faceStatus($0).isPending }
                     ? "Finding faces…" : "No faces in this moment.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                ScrollView([.horizontal, .vertical]) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(rows.indices, id: \.self) { r in
                            HStack(spacing: 8) {
                                ForEach(Array(ids.enumerated()), id: \.element) { c, id in
                                    FaceCrop(shot: model.shots[id], face: rows[r].indices.contains(c) ? rows[r][c] : nil)
                                        .frame(width: 132, height: 88)
                                        .overlay {
                                            if id == shown {
                                                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 2)
                                            }
                                        }
                                        .onTapGesture { select(id) }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
                .frame(maxHeight: 220)
            }
        }
        .background(.quaternary.opacity(0.5))
    }
}

/// A frame's ranking in words: ★ if it's the best, its score, and (`flaws`) what's wrong with it.
private struct ScoreLabel: View {
    let breakdown: BestShot.Breakdown?
    let best: Bool
    var flaws = true

    var body: some View {
        HStack(spacing: 4) {
            if best { Image(systemName: "star.fill").foregroundStyle(.yellow) }
            if let total = breakdown?.total { Text("\(Int((total * 100).rounded()))").monospacedDigit() }
            if flaws, let list = breakdown?.flaws, !list.isEmpty {
                Text(list.map(\.title).joined(separator: ", ")).foregroundStyle(.orange)
            }
        }
    }
}

/// Compare (C): two frames side by side, zoomed together (Z or the button: fit, or 100 % of
/// the full RAW, dragged together), for deciding a burst on focus. Each side shows its full RAW
/// once rendered (its preview until then; the RAF copied first if the day copy hasn't yet).
/// Space keeps the left, ⇧Space the right, ↵ keeps the left and moves on, ← → change the right
/// frame, Esc closes. Every action has a button too.
private struct CompareView: View {
    @ObservedObject var model: CullingModel
    let compare: CullView.Compare
    let ranking: CullingModel.Ranking?
    let keep: (String) -> Void
    let swapRight: (Int) -> Void
    let close: () -> Void
    @State private var zoomed = false
    /// The spot both sides show at 100 %, as a fraction of the photo (0.5, 0.5: its centre), so
    /// it's the same spot whatever each side's pixel size (a preview, or the RAW).
    @State private var center = CGPoint(x: 0.5, y: 0.5)

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                pane(compare.left, side: "Left")
                pane(compare.right, side: "Right")
            }
            .padding(8)
            HStack(spacing: 10) {
                Button(zoomed ? "Fit" : "Zoom to 100 %") { zoomed.toggle(); center = CGPoint(x: 0.5, y: 0.5) }
                    .keyboardShortcut("z", modifiers: [])
                Spacer()
                Button("Keep Left") { keep(compare.left) }
                Button("Keep Right") { keep(compare.right) }
                Button("Other Frame", systemImage: "arrow.left.arrow.right") { swapRight(1) }
                Button("Done") { close() }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    private func pane(_ id: String, side: String) -> some View {
        VStack(spacing: 4) {
            ComparePane(model: model, id: id, zoomed: zoomed, center: $center)
                // Fresh state per frame: never one frame's RAW under another's labels.
                .id(id)
            HStack(spacing: 6) {
                Text(side).fontWeight(.semibold)
                Text(model.shots[id]?.id ?? "")
                ScoreLabel(breakdown: ranking?.breakdowns[id], best: ranking?.suggested == id)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }
}

/// One side of compare: the full RAW rendered as the editor opens it (`fullResolution`, reused
/// when the frame is kept), its preview until then. At 100 % each of its pixels is one screen
/// pixel, centred on the shared `center`; dragging either side moves both.
private struct ComparePane: View {
    @ObservedObject var model: CullingModel
    let id: String
    let zoomed: Bool
    @Binding var center: CGPoint
    @State private var full: CGImage?
    @State private var loading = false
    /// `center` when a drag began.
    @State private var dragFrom: CGPoint?

    var body: some View {
        let shot = model.shots[id]
        GeometryReader { geo in
            // The picture's size in points at 100 %: the RAW (X-T1, about 4900 × 3260), or the
            // preview (1920 px on the long edge, shaped like the thumbnail) until it's rendered.
            let scale = NSScreen.main?.backingScaleFactor ?? 2
            let size = full.map { CGSize(width: CGFloat($0.width) / scale, height: CGFloat($0.height) / scale) }
                ?? Self.previewSize(shot?.thumbnail, scale: scale)
            Group {
                if let full {
                    Image(decorative: full, scale: 1).resizable().aspectRatio(contentMode: zoomed ? .fill : .fit)
                } else {
                    ShotImage(shot: shot, pixels: 1920, contentMode: zoomed ? .fill : .fit)
                }
            }
            .frame(width: zoomed ? size.width : geo.size.width, height: zoomed ? size.height : geo.size.height)
            .offset(zoomed ? CGSize(width: (0.5 - center.x) * size.width, height: (0.5 - center.y) * size.height) : .zero)
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture().onChanged { v in
                guard zoomed else { return }
                let from = dragFrom ?? center
                dragFrom = from
                center = CGPoint(x: min(max(from.x - v.translation.width / size.width, 0), 1),
                                 y: min(max(from.y - v.translation.height / size.height, 0), 1))
            }.onEnded { _ in dragFrom = nil })
        }
        .overlay(alignment: .topLeading) {
            if loading {
                Label("Loading full RAW…", systemImage: "hourglass").modifier(Badge())
            } else if full != nil {
                Text("RAW").modifier(Badge()).help("The full RAW, rendered as the editor opens it")
            }
        }
        .overlay(alignment: .topTrailing) {
            if model.isSelected(id) {
                Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.white, .green).padding(8)
            }
        }
        .task(id: shot?.key) {
            // A render already made shows at once; otherwise the preview, then the RAW.
            full = model.cachedFullResolution(of: id)
            loading = full == nil
            guard loading else { return }
            let image = await model.fullResolution(of: id)
            // A cancelled load belongs to a frame no longer shown: leave this one's state alone.
            guard !Task.isCancelled else { return }
            full = image
            loading = false
        }
    }

    private static func previewSize(_ thumbnail: CGImage?, scale: CGFloat) -> CGSize {
        let long = 1920 / scale
        let aspect = thumbnail.map { CGFloat($0.width) / CGFloat(max($0.height, 1)) } ?? 1.5
        return aspect >= 1 ? CGSize(width: long, height: long / aspect) : CGSize(width: long * aspect, height: long)
    }
}
