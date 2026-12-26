import LightsmithKit
import SwiftUI

/// The editor's right-hand panel (docs/DESKTOP-PLAN.md › Editing): the scopes and Auto, then the
/// iPhone's tools as tabs (one click to switch, each with a dot when it's changed from a new
/// edit), and the tab's controls laid out as on the iPhone (its Reset at the top): its picker,
/// the sliders in groups under small headers.
struct EditorPanel: View {
    @ObservedObject var model: MacEditorModel
    /// Presets, beside Auto.
    let presets: PresetsModel

    var body: some View {
        VStack(spacing: 0) {
            ScopesBlock(model: model, traces: model.scopes)
            if model.refinery != nil {
                // The Refinery in place of the tools, until it's saved or cancelled.
                VStack(alignment: .leading, spacing: 10) {
                    RefineryHeader(model: model)
                    RefineryTabs(model: model)
                }
                .padding(.horizontal, 14)
                    .padding(.top, 14)
                    .padding(.bottom, 8)
                Divider()
                ScrollView {
                    RefineryPanel(model: model)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                }
                .scrollIndicators(.automatic)
                .disabled(model.savingRefinery)
            } else {
                AutoRow(model: model, presets: presets)
                    .padding(.horizontal, 14)
                    .padding(.top, 14)
                    .padding(.bottom, 10)
                ZStack(alignment: .top) {
                    // The tabs faint and out of reach under the tool that's on, or Claude's
                    // proposal (their ⌘number still ends a tool with Done and shows one); the
                    // tab's panel, hidden under it, not drawn meanwhile.
                    VStack(spacing: 0) {
                        ToolTabs(model: model)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 8)
                        Divider()
                        if !model.coversTabs {
                            ScrollView {
                                ToolPanel(model: model)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                            }
                            .scrollIndicators(.automatic)
                        } else {
                            Spacer()
                        }
                    }
                    .opacity(model.coversTabs ? 0.25 : 1)
                    .allowsHitTesting(!model.coversTabs)
                    if let proposal = model.proposal {
                        // Its own per proposal: a new one's cards start unfolded as it says.
                        ClaudeProposalPanel(model: model, proposal: proposal).id(proposal.id)
                            .padding(.horizontal, 8)
                            .padding(.bottom, 8)
                    } else if let tool = model.frameTool {
                        FrameToolPanel(model: model, tool: tool)
                            .padding(.horizontal, 8)
                            .padding(.bottom, 8)
                    }
                }
            }
        }
        .disabled(model.phase != .ready)
        .background(Neutral.raised)
    }
}

/// The scopes in one dark block across the top of the panel, each on its own tile: the
/// histogram, then the vectorscope and waveform side by side. Each turns on and off from the row of names; with none
/// on, nothing is measured. They measure what's on screen, or the area marked with Area (a patch
/// of skin, say), until it's cleared.
private struct ScopesBlock: View {
    @ObservedObject var model: MacEditorModel
    @ObservedObject var traces: ScopeTraces

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                // Several can be on at once: a segmented row of toggles, as wide as there's room.
                HStack(spacing: 2) {
                    ForEach(MacEditorModel.ScopeKind.allCases) { kind in
                        let on = model.shownScopes.contains(kind)
                        Button {
                            if on { model.shownScopes.remove(kind) } else { model.shownScopes.insert(kind) }
                        } label: {
                            Text(kind.rawValue)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .frame(maxWidth: .infinity)
                                .foregroundStyle(on ? Color(white: 0.95) : Color(white: 0.55))
                                .background {
                                    if on {
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .fill(Color(white: 0.23))
                                            .shadow(color: .black.opacity(0.4), radius: 1, y: 1)
                                    }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(on ? "Hide the \(kind.rawValue.lowercased())" : "Show the \(kind.rawValue.lowercased())")
                    }
                }
                .padding(2)
                .background(Color(white: 0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color(white: 0.17), lineWidth: 1))
                ScopeAreaButtons(model: model)
            }
            .padding(.bottom, 2)
            if model.shownScopes.contains(.histogram) {
                HistogramGraph(histogram: traces.current.histogram)
                    .equatable()
                    .overlay { ProbeMark(probe: model.probe, graph: .histogram) }
                    .frame(height: 74)
                    .help("Red, green and blue, with luma in white")
            }
            let vector = model.shownScopes.contains(.vectorscope), wave = model.shownScopes.contains(.waveform)
            if vector || wave {
                // They span the block's width and grow with it, in the shape they have at the
                // panel's default (120 tall there), up to a height, as the tools below them share
                // what's left of the window: past it they stay that tall and the waveform widens.
                // On its own, the vectorscope is a square as wide as the block. Either way the
                // block stays as tall as what's in it.
                let alone = vector && !wave
                WidthScaled(ratio: alone ? 1 : 300 / 120, maxHeight: alone ? .infinity : 220) {
                    HStack(spacing: 8) {
                        if vector {
                            Vectorscope(trace: traces.current.vector, zoom: model.scopeZoom)
                                .overlay { ProbeMark(probe: model.probe, graph: .vectorscope(zoom: model.scopeZoom)) }
                                .aspectRatio(1, contentMode: .fit)
                                .onTapGesture { model.scopeZoom = model.scopeZoom == 1 ? 2 : 1 }
                                .help("Vectorscope (click for 2×)")
                        }
                        if wave {
                            Waveform(trace: traces.current.waveform)
                                .overlay { ProbeMark(probe: model.probe, graph: .waveform) }
                                .help("Luma waveform")
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
        .background(Color(white: 0.11))
    }
}

/// The pixel under the pointer, over a scope: on its own, so a move of the mouse redraws only
/// the mark.
private struct ProbeMark: View {
    enum Graph { case vectorscope(zoom: Double), waveform, histogram }
    @ObservedObject var probe: PixelProbe
    let graph: Graph

    var body: some View {
        if let current = probe.current {
            switch graph {
            case .vectorscope(let zoom): VectorscopeProbeMark(probe: current, zoom: zoom)
            case .waveform: ScopeProbeLine(probe: current, graph: .waveform)
            case .histogram: ScopeProbeLine(probe: current, graph: .histogram)
            }
        }
    }
}

/// Lays its content out across the whole width it's offered, `width / ratio` tall but no taller
/// than `maxHeight`, whatever height is on offer: so the scopes take the block's width and the
/// block hugs them.
private struct WidthScaled: Layout {
    let ratio: CGFloat, maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 300
        return CGSize(width: width, height: min(width / ratio, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center,
                          proposal: ProposedViewSize(bounds.size))
        }
    }
}

/// Area, an icon (its name on hover): arms a drag over the picture to mark what the scopes
/// measure; with an area marked, a cross clears it (back to what's on screen).
private struct ScopeAreaButtons: View {
    @ObservedObject var model: MacEditorModel

    var body: some View {
        HStack(spacing: 2) {
            let armed = model.selectingScopeRegion, marked = model.scopeRegion != nil
            Button {
                model.selectingScopeRegion.toggle()
            } label: {
                Image(systemName: "viewfinder")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .foregroundStyle(armed || marked ? Color.white : Color.white.opacity(0.4))
                    .background(armed ? Color.accentColor.opacity(0.6) : marked ? Color.white.opacity(0.14) : .clear,
                                in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(model.cropping)
            .accessibilityLabel("Area")
            .help(armed ? "Drag over the picture to mark the area (⇧R; a click goes back to the whole view)"
                  : marked ? "Area: measuring the marked area; mark another (⇧R)"
                  : "Area: measure only part of the picture by dragging over it (⇧R)")
            if marked {
                Button {
                    model.scopeRegion = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.6))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Measure what's on screen again")
            }
        }
    }
}

/// Auto, as on the iPhone: one button that sets the photo's light, colour, faces and detail;
/// right after, the same button undoes it, and once anything changes it's Auto again. While
/// it works it shows the stage it's at; ⓘ shows what the last Auto read and set.
private struct AutoRow: View {
    @ObservedObject var model: MacEditorModel
    let presets: PresetsModel
    @State private var details = false

    var body: some View {
        HStack(spacing: 8) {
            if model.autoRunning {
                ProgressView().controlSize(.small)
                Text(model.autoStage ?? "Auto…").foregroundStyle(.secondary).lineLimit(1)
            } else if model.canUndoAuto {
                Button { model.auto() } label: { Label("Undo Auto", systemImage: "arrow.uturn.backward") }
                    .help("Back to the edit before Auto (A)")
            } else {
                Button { model.auto() } label: { Label("Auto", systemImage: "wand.and.stars") }
                    .help("Set the light, colour, faces and detail for this photo (A)")
            }
            Spacer()
            PresetsButton(presets: presets, editor: model, disabled: model.readOnly || model.phase != .ready)
            if model.autoReport != nil, !model.autoRunning {
                Button { details = true } label: { Image(systemName: "info.circle") }
                    .buttonStyle(.borderless)
                    .help("What Auto read and set")
                    .popover(isPresented: $details, arrowEdge: .leading) {
                        if let report = model.autoReport { AutoDetails(report: report) }
                    }
            }
        }
        .font(.callout)
        .disabled(model.readOnly)
    }
}

private struct AutoDetails: View {
    let report: MacEditorModel.AutoReport

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(format: "Auto · %.1f s", report.seconds)).font(.headline)
                if !report.applied { Text("Not applied: the edit changed while Auto worked.").foregroundStyle(.secondary) }
                if !report.scene.isEmpty {
                    Text("Scene").font(.subheadline.weight(.semibold))
                    ForEach(report.scene, id: \.name) { item in
                        HStack {
                            Text(item.name)
                            Spacer()
                            ProgressView(value: item.weight).frame(width: 80)
                            Text(String(format: "%.0f%%", item.weight * 100)).monospacedDigit().frame(width: 40, alignment: .trailing)
                        }
                    }
                }
                if report.changes.isEmpty {
                    Text("Nothing changed.").foregroundStyle(.secondary)
                } else {
                    Text("Changes").font(.subheadline.weight(.semibold))
                    ForEach(report.changes) { c in
                        HStack {
                            Text("\(c.tool) · \(c.name)")
                            Spacer()
                            Text(c.before).foregroundStyle(.secondary)
                            Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.tertiary)
                            Text(c.after)
                        }
                        .monospacedDigit()
                    }
                }
                Text("Why").font(.subheadline.weight(.semibold))
                ForEach(Array(report.notes.enumerated()), id: \.offset) { _, note in
                    Text(note).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            .padding(16)
        }
        .frame(width: 380, height: 460)
    }
}

/// The tools, one tab each (⌘1–⌘6): an icon over its name, raised in neutral grey when chosen (as
/// a `PageTab`: green is for what's switched on), a dot when the tool's values differ from a new
/// edit's. Crop and Remove, which change what's in the frame, are the toolbar's (`FrameToolPanel`).
private struct ToolTabs: View {
    @ObservedObject var model: MacEditorModel

    /// Portrait only when the photo has people (or it's the tab shown, so it doesn't go from
    /// under you).
    private var tools: [MacEditorModel.Tool] {
        MacEditorModel.Tool.panels.filter { $0 != .portrait || model.showsPortrait || model.tool == .portrait }
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(tools.enumerated()), id: \.element) { index, tool in
                IconTab(title: tool.rawValue, systemImage: tool.systemImage, selected: model.tool == tool,
                        dot: model.changes.contains(.tool(tool)), number: index + 1) { model.showTool(tool) }
            }
        }
    }
}

/// Crop or Remove while it's on (docs/PORTRAIT-PLAN.md › Crop and Remove as tool modes): a
/// bordered panel over the tabs, the tool's name and Reset at the top, its controls, then Cancel
/// (Esc: the tool's part of the edit back as it started) and Done.
private struct FrameToolPanel: View {
    @ObservedObject var model: MacEditorModel
    let tool: MacEditorModel.FrameTool

    var body: some View {
        OverTabsPanel(tint: Color.lightsmith,
                      cancel: .init(label: "Cancel", help: "Put \(tool.tool.rawValue)'s changes back as they were (Esc)") { model.finishTool(keep: false) },
                      done: .init(label: "Done", help: tool == .crop ? "Keep the crop (↵, or C)" : "Keep the removals (↵ with nothing marked, or R)") {
                          model.finishTool(keep: true)
                      }) {
            PanelTitle(name: tool.tool.rawValue, canReset: model.canReset) { model.resetTool() }
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                switch tool {
                case .crop: CropControls(model: model)
                case .remove: RemoveControls(model: model)
                }
            }
        }
    }
}

/// A panel over the tabs while a mode is on (Crop, Remove, Claude's proposal), bordered in its
/// tint: its title, its controls (scrolling), then its Cancel (Esc) and Done (↵).
struct OverTabsPanel<Title: View, Content: View>: View {
    struct Action {
        let label: String
        let help: String
        let run: () -> Void
        init(label: String, help: String, _ run: @escaping () -> Void) { (self.label, self.help, self.run) = (label, help, run) }
    }

    let tint: Color
    let cancel: Action
    let done: Action
    /// Done as the call to action: large, filling the row beside Cancel (Claude's Apply).
    var prominentDone = false
    @ViewBuilder let title: Title
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            title
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            Divider()
            ScrollView {
                content.padding(12)
            }
            .scrollIndicators(.automatic)
            Divider()
            HStack(spacing: 10) {
                Button(cancel.label, action: cancel.run).help(cancel.help)
                    .controlSize(prominentDone ? .large : .regular)
                Spacer(minLength: 0)
                Button(action: done.run) {
                    Text(done.label)
                        .fontWeight(prominentDone ? .semibold : .regular)
                        .frame(maxWidth: prominentDone ? .infinity : nil)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(prominentDone ? .large : .regular)
                .tint(tint)
                .help(done.help)
            }
            .padding(12)
        }
        .background(Neutral.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(tint, lineWidth: 1.5))
    }
}

/// A tool's or Refinery page's name over its controls, with its Reset: a title in the primary
/// colour, above the dim spaced capitals of its sections (`SectionHeader`).
struct PanelTitle: View {
    let name: String
    var resetName: String?
    let canReset: Bool
    let reset: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(name).font(.headline)
            Spacer()
            ResetButton(name: resetName ?? name, enabled: canReset, action: reset)
        }
    }
}

/// One of a row of tabs (the tools, the Refinery's pages): an icon over its name, raised in
/// neutral grey when chosen, a dot when changed; ⌘`number` picks it.
struct IconTab: View {
    let title: String
    let systemImage: String
    let selected: Bool
    let dot: Bool
    let number: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 15))
                    .frame(height: 18)
                Text(title).font(.caption)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .foregroundStyle(selected ? Color.primary : .secondary)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.13))
                        .shadow(color: .black.opacity(0.35), radius: 1, y: 0.5)
                }
            }
            .overlay(alignment: .topTrailing) {
                if dot {
                    Circle().fill(Color.lightsmith).frame(width: 5, height: 5).padding(5)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(KeyEquivalent(Character("\(number)")), modifiers: .command)
        .help("\(title) (⌘\(number))")
    }
}

/// The tab's controls, its Reset at the top where it's always in reach: beside Color's page tabs
/// (the page shown), in the Masks header (the selected mask), otherwise by the tool's name.
private struct ToolPanel: View {
    @ObservedObject var model: MacEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.tool != .color, model.tool != .masks {
                PanelTitle(name: model.tool.rawValue, resetName: model.resetName, canReset: model.canReset) { model.resetTool() }
            }
            switch model.tool {
            case .stock: StockControls(model: model)
            case .light: LightControls(model: model)
            case .color: ColorControls(model: model)
            case .portrait: PortraitControls(model: model)
            case .masks: MaskControls(model: model)
            case .detail: DetailControls(model: model)
            // The toolbar's, in `FrameToolPanel`.
            case .crop, .remove: EmptyView()
            }
        }
    }
}

/// A page's or tool's Reset: a small arrow, named in its tooltip; dimmed when nothing would change.
struct ResetButton: View {
    let name: String
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 12, weight: .medium))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(!enabled)
        .help("Reset \(name)")
        .accessibilityLabel("Reset \(name)")
    }
}

/// A panel slider: a `ScrubSlider` on one of the edit's values, its track (`SliderTrack`) showing
/// which way it goes; dragging it marks the editor busy (`MacEditorModel.setDragging`).
struct EditSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: String?
    let defaultValue: Double
    /// Not observed: only told of drags, so an edit elsewhere doesn't redraw every slider.
    let model: MacEditorModel
    var display: ((Double) -> String)?
    var track: SliderTrack
    /// Hears the drag start and end.
    var onEditing: ((Bool) -> Void)?
    @State private var id = UUID()

    init(_ title: String, value: Binding<Double>, range: ClosedRange<Double> = SliderRange.standard, format: String? = nil,
         defaultValue: Double = 0, model: MacEditorModel, display: ((Double) -> String)? = nil,
         track: SliderTrack = .plain, onEditing: ((Bool) -> Void)? = nil) {
        self.title = title
        _value = value
        self.range = range
        self.format = format
        self.defaultValue = defaultValue
        self.model = model
        self.display = display
        self.track = track
        self.onEditing = onEditing
    }

    /// One of the edit's whole-frame sliders (`EditControl`): its label, range, start, readout and track from the table.
    init(_ control: EditControl, model: MacEditorModel, onEditing: ((Bool) -> Void)? = nil) {
        self.init(control.title, value: Binding(get: { control.get(model.settings) }, set: { control.set(&model.settings, $0) }),
                  range: control.range, defaultValue: control.defaultValue(model.settings), model: model, display: control.label,
                  track: control.track, onEditing: onEditing)
    }

    var body: some View {
        ScrubSlider(title: title, label: label, value: $value, range: range, anchor: defaultValue, track: track) { editing in
            model.setDragging(editing ? id : nil)
            onEditing?(editing)
        }
        // Taken away mid-drag (Claude's proposal over the tabs, a tool started by key): its
        // release never comes, so the drag ends here (its change a step, autosave let go).
        .onDisappear {
            guard model.activeControl == id else { return }
            model.setDragging(nil)
            onEditing?(false)
        }
    }

    private var label: String {
        if let display { return display(value) }
        if let format { return String(format: format, value) }
        return String(Int((value * 100).rounded()))
    }
}

/// The panel's slider, a row to scrub: the name and value over a thin bar (`SliderTrack`'s
/// colours) with a faint tick where the value starts, when that's inside, and a marker at the
/// value. The pointer is the sideways two-arrow. Drag anywhere on the row: it moves by how far the pointer goes, never jumping to the
/// press (`ScrubDrag`); Option-drag a fifth as fast. A double-click puts it back to `anchor`.
/// Reached with Tab (keyboard navigation on, as a system slider is), the arrows step it a
/// hundredth of its span, with Option a five-hundredth.
struct ScrubSlider: View {
    let title: String
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let anchor: Double
    var track: SliderTrack = .plain
    let editingChanged: (Bool) -> Void
    @State private var grab: ScrubDrag?
    @State private var hovering = false
    @State private var width: CGFloat = 0
    @FocusState private var focused: Bool
    @Environment(\.sliderTitleAccent) private var accent

    private static let height: CGFloat = 34, inset: CGFloat = 8

    var body: some View {
        let lit = hovering || grab != nil || focused
        let changed = abs(value - anchor) > 1e-6
        VStack(spacing: 0) {
            HStack {
                Text(title).foregroundStyle(accent ? Color.accentColor : Color.white.opacity(lit ? 0.92 : 0.78))
                Spacer()
                Text(label).monospacedDigit().fontWeight(.medium).foregroundStyle(changed ? .primary : .secondary)
            }
            .font(.callout)
            .frame(height: 21)
            ScrubBar(value: range.fraction(of: value), anchor: range.fraction(of: anchor), track: track, lit: lit)
                .frame(height: 12)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Self.inset)
        .frame(height: Self.height)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.white.opacity(grab != nil ? 0.09 : lit ? 0.05 : 0)))
        .contentShape(Rectangle())
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onHover { hovering = $0 }
        .pointerStyle(.frameResize(position: .trailing, directions: .all))
        .gesture(DragGesture(minimumDistance: 1)
            .onChanged { g in
                let fine = NSEvent.modifierFlags.contains(.option)
                if grab == nil {
                    editingChanged(true)
                    grab = ScrubDrag(value: value, x: g.startLocation.x, speed: fine ? 0.2 : 1)
                }
                guard var drag = grab else { return }
                let next = drag.value(at: g.location.x, speed: fine ? 0.2 : 1, current: value, width: width - 2 * Self.inset, range: range)
                if drag != grab { grab = drag }
                if next != value { value = next }
            }
            .onEnded { _ in
                grab = nil
                editingChanged(false)
            })
        .onTapGesture(count: 2) { value = anchor.clamped(to: range) }
        .focusable(interactions: .activate)
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat]) { press in
            let up = press.key == .rightArrow || press.key == .upArrow
            let step = (range.upperBound - range.lowerBound) / (press.modifiers.contains(.option) ? 500 : 100)
            value = (value + (up ? step : -step)).clamped(to: range)
            return .handled
        }
        .help("Drag sideways · Option-drag for fine values · double-click to reset")
        .animation(.easeOut(duration: 0.12), value: lit)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(label)
        .accessibilityAdjustableAction { direction in
            let step = (range.upperBound - range.lowerBound) / 100
            value = (value + (direction == .increment ? step : -step)).clamped(to: range)
        }
    }

}

/// The panel's chips and small buttons: a soft rounded fill that lifts under the pointer; selected,
/// the accent's tint with a hairline of it.
struct ChipStyle: ButtonStyle {
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        ChipBody(configuration: configuration, selected: selected)
    }

    private struct ChipBody: View {
        let configuration: Configuration
        let selected: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
            configuration.label
                .font(.callout)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .foregroundStyle(selected ? Color.white : Color.primary.opacity(enabled ? 0.85 : 0.35))
                .background(shape.fill(selected ? Color.lightsmith.opacity(configuration.isPressed ? 0.45 : 0.32)
                                                : Color.white.opacity(configuration.isPressed ? 0.16 : hovering && enabled ? 0.11 : 0.065)))
                .overlay(shape.strokeBorder(selected ? Color.lightsmith : Color.white.opacity(0.06), lineWidth: 1))
                .contentShape(shape)
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.1), value: hovering)
        }
    }
}

/// Tabs: which page (or curve) shows, not a setting. Segments in one recessed track, the shown one
/// raised in neutral grey, so they never read as a chip that's switched on (green, `ChipStyle`).
struct TabBar<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.black.opacity(0.28)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(0.05), lineWidth: 1))
    }
}

/// One tab in a `TabBar`: a dot when its page is changed from a new edit.
struct PageTab: View {
    let title: String
    let selected: Bool
    var dot = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title).lineLimit(1)
                if dot { Circle().fill(Color.lightsmith).frame(width: 5, height: 5) }
            }
            .font(.callout.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected ? Color.primary : Color.secondary.opacity(hovering ? 1 : 0.85))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.15))
                        .shadow(color: .black.opacity(0.35), radius: 1, y: 0.5)
                } else if hovering {
                    RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.05))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// A group title in a tool's controls, as on the iPhone: small caps-style, dimmer and spaced
/// well above the sliders so it doesn't read as another slider's label. `first` for a tool with
/// no picker, which starts with one.
struct SectionHeader: View {
    let title: String
    let first: Bool
    /// A dot after it: Portrait's person has values of their own here.
    let dot: Bool
    init(_ title: String, first: Bool = false, dot: Bool = false) { (self.title, self.first, self.dot) = (title, first, dot) }

    var body: some View {
        HStack(spacing: 5) {
            Text(title.uppercased())
                .font(.caption.weight(.semibold))
                .tracking(0.8)
                .foregroundStyle(.secondary)
            if dot { Circle().fill(Color.lightsmith).frame(width: 5, height: 5) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, first ? 4 : 12)
    }
}

/// A row of chips (Pick Grey and As Shot; Rotate and Flip; Basic, Mixer and Wheels), green when
/// selected.
struct Chip: View {
    let title: String
    var systemImage: String?
    var selected = false
    var dot = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage { Image(systemName: systemImage) }
                Text(title).lineLimit(1)
                if dot { Circle().fill(Color.lightsmith).frame(width: 5, height: 5) }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(ChipStyle(selected: selected))
    }
}

struct Note: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Tools

/// Stock: the stocks and imported LUTs as pictures of this photo, the pick's caption and
/// Intensity, then the stock's effects.
private struct StockControls: View {
    @ObservedObject var model: MacEditorModel
    @State private var renaming: RefinedStock?

    private let columns = [GridItem(.adaptive(minimum: 78), spacing: 8)]

    var body: some View {
        let choice = StockChoice(model.settings)
        LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
            ForEach(StockLibrary.all) { stock in
                card(stock.name, choice: .stock(stock.id), selected: choice == .stock(stock.id))
            }
            // Refined stocks: a photo on an older version of one still shows it chosen.
            ForEach(model.refinedStocks) { stock in
                card(stock.displayName, choice: .refined(stock.version), selected: onStock(choice, stock.id))
                    .contextMenu {
                        Button("Edit in Refinery") { model.editInRefinery(stock.id) }.disabled(stock.isReadOnly)
                        Button("Rename…") { renaming = stock }.disabled(stock.isReadOnly)
                        Divider()
                        Button("Delete…", role: .destructive) { model.deleteStock(stock) }
                    }
            }
            Button { model.newStock() } label: {
                VStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                        .overlay(Image(systemName: "slider.horizontal.3").foregroundStyle(.secondary))
                        .aspectRatio(1, contentMode: .fit)
                    Text("New Stock").font(.caption).lineLimit(1)
                }
            }
            .buttonStyle(.plain)
            .disabled(model.readOnly)
            .help("Make a stock of your own in the Refinery, starting from this one")
            ForEach(model.customLooks) { ref in
                card(ref.name, choice: .custom(ref), selected: choice == .custom(ref))
                    .contextMenu { Button("Remove Look", role: .destructive) { model.removeLook(ref) } }
            }
            Button { model.importLook() } label: {
                VStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                        .overlay(Image(systemName: "plus").foregroundStyle(.secondary))
                        .aspectRatio(1, contentMode: .fit)
                    Text("Import LUT").font(.caption).lineLimit(1)
                }
            }
            .buttonStyle(.plain)
        }
        .renameAlert("Rename Stock", item: $renaming, name: \.name) { model.renameStock($0, to: $1) }
        Note(caption(choice))
        if let update = model.lastStockUpdate {
            Button("Undo Update to the New \(update.name)") { model.undoStockUpdate() }
                .controlSize(.small)
        }
        if choice.intensity != nil {
            EditSlider(.stockIntensity, model: model)
        }
        SectionHeader("Optics")
        EditSlider(.halation, model: model)
        EditSlider(.vignette, model: model)
        SectionHeader("Grain")
        EditSlider(.grain, model: model)
        EditSlider(.grainSize, model: model)
            .disabled(model.settings.grain <= 0.001)
        Note("Click the photo to see grain and halation at 100 %: like film, they mostly disappear when the whole picture is small.")
    }

    private func caption(_ choice: StockChoice) -> String {
        switch choice {
        case .stock(let id):
            return StockLibrary.stock(id)?.header.description ?? "Not on this Mac: shown as Neutral."
        case .refined(let version):
            guard let made = RefinedStocks.shared.version(version) else {
                return "This refined stock hasn't reached this Mac yet: shown as Neutral until it does."
            }
            let older = model.refinedStocks.contains { $0.id == made.stock && $0.version != version }
            return "Refined from \(made.baseStock?.name ?? "a stock") in the Refinery."
                + (older ? " This photo is on an earlier version: click the card for the latest." : " Right-click it to change it.")
        case .custom(let ref):
            return model.customLookMissing
                ? "\(ref.name) isn't on this Mac (imported on another device): import it again to see it."
                : "Imported LUT, after Neutral. Made for Rec.709 / sRGB pictures. Right-click to remove."
        }
    }

    /// The photo is on one of `stock`'s versions.
    private func onStock(_ choice: StockChoice, _ stock: UUID) -> Bool {
        guard case .refined(let version) = choice else { return false }
        return RefinedStocks.shared.version(version)?.stock == stock
    }

    private func card(_ title: String, choice: StockChoice, selected: Bool) -> some View {
        Button { model.settings = choice.applied(to: model.settings) } label: {
            VStack(spacing: 3) {
                Color.gray.opacity(0.2)
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        if let image = model.stockThumbnails[choice.id] {
                            Image(decorative: image, scale: 1).resizable().scaledToFill()
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? Color.lightsmith : .clear, lineWidth: 2))
                Text(title).font(.caption).lineLimit(1)
                    .foregroundStyle(selected ? Color.lightsmith : .primary)
            }
        }
        .buttonStyle(.plain)
    }
}

private struct LightControls: View {
    @ObservedObject var model: MacEditorModel

    var body: some View {
        WhiteBalanceControls(model: model)
        SectionHeader("Exposure")
        EditSlider(.exposure, model: model)
        EditSlider(.contrast, model: model)
        HStack(spacing: 6) {
            SectionHeader("Tones")
            Button { model.toneMap = model.toneMap == nil ? .change(.both) : nil } label: {
                Image(systemName: model.toneMap != nil ? "eye.fill" : "eye")
                    .foregroundStyle(model.toneMap != nil ? Color.accentColor : .secondary)
            }
            .buttonStyle(.borderless)
            .padding(.top, 12)
            .help(model.toneMap != nil ? "Hide the tone map"
                  : "Show the tone map: what Shadows and Highlights do, darkened blue and brightened orange")
        }
        if let shown = model.toneMap {
            Picker("Tone map", selection: Binding(get: { shown }, set: { model.toneMap = $0 })) {
                Text("Change").tag(ToneMapView.change(.both))
                Text("Area").tag(ToneMapView.change(.area))
                Text("Curve").tag(ToneMapView.change(.curve))
                Text("Areas").tag(ToneMapView.areas)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .help("Change: how far each pixel moves (Area: the area grid's part only; Curve: the tone curve's). "
                  + "Areas: the areas the grid sees, at the brightness they'll get, the dark zone blue, the bright zone orange")
        }
        EditSlider(.highlights, model: model)
        EditSlider(.highlightsArea, model: model)
        EditSlider(.shadows, model: model)
        EditSlider(.shadowsArea, model: model)
        EditSlider(.whites, model: model)
        EditSlider(.blacks, model: model)
        SectionHeader("Haze")
        EditSlider(.dehaze, model: model)
    }
}

/// Color: a tab for each page (a dot on pages with edits), a line saying what a refined stock
/// also adjusts, then the page: Vibrance, Saturation, Density and Soften; the colour
/// editor's ranges (`ColorStudioPanel.swift`); the four balance wheels.
private struct ColorControls: View {
    @ObservedObject var model: MacEditorModel

    var body: some View {
        HStack(spacing: 6) {
            TabBar {
                HStack(spacing: 2) {
                    ForEach(ColorPage.allCases) { page in
                        PageTab(title: page.rawValue, selected: model.colorPage == page, dot: model.changes.contains(.color(page))) {
                            model.colorPage = page
                        }
                    }
                }
            }
            ResetButton(name: model.resetName, enabled: model.canReset) { model.resetTool() }
        }
        // The stock's own settings are never controls here (docs/STOCK-REFINERY-PLAN.md).
        if let version = EditRenderer.refinedStock(model.settings) {
            let name = RefinedStocks.shared.name(ofVersion: version.id) ?? "The stock"
            let parts = version.parts
            Note(parts.isEmpty ? "\(name) is a refined stock. This page's settings go on top of it."
                 : "\(name) also adjusts colour (\(parts.joined(separator: ", "))). This page's settings go on top.")
            if let stock = model.editableStock {
                Button("Edit \(stock.displayName) in Refinery") { model.editInRefinery(stock.id) }
                    .controlSize(.small)
                    .disabled(model.readOnly)
            }
        }
        switch model.colorPage {
        case .basic:
            SectionHeader("Saturation")
            EditSlider(.vibrance, model: model)
            EditSlider(.saturation, model: model)
            EditSlider(.density, model: model)
                .help(EditControl.density.help)
            EditSlider(.soften, model: model)
        case .editor:
            StudioRangesPage(model: model)
        case .balance:
            BalanceControls(model: model, grading: $model.settings.colorGrading, master: $model.settings.colorStudio.master)
        }
        if model.colorPage != .basic {
            Button("Save Colour as Stock…") { model.saveColourAsStock() }
                .controlSize(.small)
                .disabled(!model.canSaveColourAsStock || model.readOnly)
                .help(model.settings.refinedVersion != nil || model.settings.look != nil
                      ? "Works on a built-in stock: this photo's is refined or a LUT"
                      : "This photo's ranges, Density, Offset and wheels as a new stock, in the Refinery")
                .padding(.top, 10)
        }
    }
}

/// The Refinery's top: what's being made, Cancel and Save.
private struct RefineryHeader: View {
    @ObservedObject var model: MacEditorModel

    var body: some View {
        let r = model.refinery
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Refinery", systemImage: "slider.horizontal.3").font(.headline)
                Spacer()
                Button("Cancel") { model.cancelRefinery() }.disabled(model.savingRefinery)
                Button("Save") { model.saveRefinery() }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.lightsmith)
                    .disabled(!model.canSaveRefinery)
            }
            .controlSize(.small)
            TextField("Stock name", text: Binding(get: { model.refinery?.name ?? "" }, set: { model.renameDraft($0) }))
                .textFieldStyle(.roundedBorder)
            Note(r?.existing == true
                 ? "Changing a stock: Save makes a new version; photos on the earlier one stay there unless you update them."
                 : "A new stock, shown on this photo with the rest of its edit on top.")
        }
    }
}

/// The Refinery's pages as tabs, as the tools' (⌘1–⌘6 while it's open), each with a dot when
/// it's changed.
private struct RefineryTabs: View {
    @ObservedObject var model: MacEditorModel

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(MacEditorModel.RefineryPage.allCases.enumerated()), id: \.element) { index, page in
                IconTab(title: page.rawValue, systemImage: page.systemImage, selected: model.refineryPage == page,
                        dot: model.isAdjusted(page), number: index + 1) { model.refineryPage = page }
            }
        }
    }
}

/// The Refinery's page shown, its Reset by its name (as a tool's): the base stock and the
/// effects a photo starts with, ranges, balance wheels with Density, film tone, curves, warp, on
/// the draft (`MacEditorModel.studio`).
private struct RefineryPanel: View {
    @ObservedObject var model: MacEditorModel

    private func draft<T>(_ path: WritableKeyPath<MacEditorModel.DraftSettings, T>) -> Binding<T> {
        Binding(get: { model.draft[keyPath: path] }, set: { model.draft[keyPath: path] = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelTitle(name: model.refineryPage.rawValue, canReset: model.isAdjusted(model.refineryPage)) {
                model.resetRefineryPage()
            }
            switch model.refineryPage {
            case .stock:
                RefineryStockPage(model: model, draft: draft(\.self))
            case .editor:
                StudioRangesPage(model: model)
            case .balance:
                BalanceControls(model: model, grading: draft(\.grading), master: draft(\.studio.master))
                EditSlider("Density", value: draft(\.studio.density), model: model)
                    .help("Resolve's Color Density: rich colours deeper, as film dyes are (or, below 0, lighter and paler)")
            case .tone:
                FilmTonePage(model: model, tone: draft(\.film))
            case .curves:
                StudioCurvesPage(model: model)
            case .warp:
                StudioWarpPage(model: model)
            }
        }
    }
}

/// The Refinery's Stock page: the base stock and its Intensity, then the grain and halation a
/// photo starts with when it picks the stock (the base's until changed; Reset goes back to them).
private struct RefineryStockPage: View {
    @ObservedObject var model: MacEditorModel
    @Binding var draft: MacEditorModel.DraftSettings

    /// The effects shown: the draft's own, else its base's.
    private var effects: FilmEffects { model.refinery?.draft.startingEffects ?? .none }

    /// One effect's slider: setting it makes the draft's own effects.
    private func effect(_ key: WritableKeyPath<FilmEffects, Double>) -> Binding<Double> {
        Binding(get: { effects[keyPath: key] }, set: { var e = effects; e[keyPath: key] = $0; draft.effects = e })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionHeader("Base")
            Picker("Stock", selection: $draft.base) {
                ForEach(StockLibrary.all) { Text($0.name).tag($0.id) }
            }
            .controlSize(.small)
            EditSlider("Intensity", value: $draft.baseAmount, range: 0...1, defaultValue: 1, model: model,
                       display: EditControl.stockIntensity.label)
            SectionHeader("Starting Effects")
            EditSlider("Halation", value: effect(\.halation), range: 0...1, model: model)
            EditSlider("Grain", value: effect(\.grain), range: 0...1, model: model)
            EditSlider("Grain Size", value: effect(\.grainSize), range: 0...1, defaultValue: EditSettings.defaultGrainSize,
                       model: model, display: EditControl.grainSize.label)
                .disabled(effects.grain <= 0.001)
            Note(draft.effects == nil
                 ? "Where a photo's grain and halation start when it picks this stock: the base's for now. Each photo can still change them."
                 : "Where a photo's grain and halation start when it picks this stock. Each photo can still change them.")
        }
    }
}

/// The Refinery's Tone page (`FilmTone`): a sketch of what every slider does to the tones, then
/// Contrast about a pivot, on the base stock's light, and Toe, Shoulder, Fade and White point on
/// the finished tones.
private struct FilmTonePage: View {
    @ObservedObject var model: MacEditorModel
    @Binding var tone: FilmTone

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            FilmToneSketch(tone: tone, base: model.draft.base, baseAmount: model.draft.baseAmount,
                           photo: .init(model.settings))
                .overlay(FilmToneHoverLine(probe: model.studioProbe))
                .frame(height: 120)
                .padding(.top, 4)
            SectionHeader("Contrast")
            EditSlider("Contrast", value: $tone.contrast, model: model)
                .help("The stock's curve steeper or flatter, in stops from the pivot, before its own roll-off")
            EditSlider("Pivot", value: $tone.pivot, range: FilmTone.pivotRange, model: model,
                       display: { String(format: "%+.1f stops", $0) })
                .help("The tone Contrast turns about, in stops from mid-grey: it stays where it is")
            SectionHeader("Ends")
            EditSlider("Toe", value: $tone.toe, model: model)
                .help("A longer, softer roll-off into black; below 0, shadows held open")
            EditSlider("Shoulder", value: $tone.shoulder, model: model)
                .help("A longer, softer roll-off into white; below 0, brighter upper tones")
            EditSlider("Fade", value: $tone.fade, range: SliderRange.unit, model: model)
                .help("Black lifted, as faded film or a matte print (colour kept)")
            EditSlider("White Point", value: $tone.whitePoint, range: SliderRange.unit, model: model)
                .help("White brought down, as a print's paper (colour kept)")
        }
    }
}

/// What the Tone page does to the finished tones, over the unchanged diagonal: a grey ramp
/// through the base stock (mixed with Standard by its amount, as rendered) with Contrast about
/// the pivot and without, each then through Toe, Shoulder, Fade and White point; the pivot's
/// tone marked. All at the photo's Intensity, Exposure and Contrast, as the renderer has them
/// (`EditRenderer`'s film step). Without the base stock's tables, the last four alone.
private struct FilmToneSketch: View {
    let tone: FilmTone
    let base: String
    let baseAmount: Double
    let photo: Photo

    /// What the photo's own edit brings to the stock.
    struct Photo: Equatable {
        let amount: Double, exposure: Double, contrast: Double
        init(_ s: EditSettings) { (amount, exposure, contrast) = (s.stockAmount, s.baseExposure + s.exposure, s.contrast) }
    }

    /// How many steps the grey ramp takes across the stock's input.
    private static let steps = 128

    /// The curve's points, before → after, and the pivot's.
    private func points() -> (curve: [(Double, Double)], pivot: (Double, Double)?) {
        let tone = tone.faded(photo.amount)
        guard let stock = StockLibrary.stock(base) else {
            return ((0...64).map { i in let x = Double(i) / 64; return (x, tone.luma(x)) }, nil)
        }
        let input = stock.header.input
        /// The finished tone (sRGB-encoded luma) of scene grey `stops` from mid-grey, with
        /// `film`'s Contrast and pivot.
        func shown(_ stops: Double, _ film: FilmTone) -> Double {
            let v = stock.render(linear: SIMD3(repeating: Float(input.middleGrey * pow(2, stops))), amount: baseAmount * photo.amount,
                                 standard: StockLibrary.standard, exposure: photo.exposure, contrast: photo.contrast, tone: film)
            return SRGB.luma(Double(v.x), Double(v.y), Double(v.z))
        }
        func point(_ stops: Double) -> (Double, Double) { (shown(stops, FilmTone()), tone.luma(shown(stops, tone))) }
        let curve = (0...Self.steps).map { i in
            point(input.minStops + (input.maxStops - input.minStops) * Double(i) / Double(Self.steps))
        }
        return (curve, point(tone.pivot))
    }

    var body: some View {
        Canvas { context, size in
            let box = FilmToneHoverLine.box(size)
            func point(_ x: Double, _ y: Double) -> CGPoint {
                CGPoint(x: box.minX + x.clamped(to: 0...1) * box.width, y: box.maxY - y.clamped(to: 0...1) * box.height)
            }
            context.fill(Path(roundedRect: box, cornerRadius: 4), with: .color(.black.opacity(0.25)))
            var grid = Path()
            for f in [0.25, 0.5, 0.75] {
                grid.move(to: point(f, 0)); grid.addLine(to: point(f, 1))
                grid.move(to: point(0, f)); grid.addLine(to: point(1, f))
            }
            context.stroke(grid, with: .color(.white.opacity(0.06)), lineWidth: 1)
            var diagonal = Path()
            diagonal.move(to: point(0, 0)); diagonal.addLine(to: point(1, 1))
            context.stroke(diagonal, with: .color(.white.opacity(0.18)), lineWidth: 1)
            let (samples, pivot) = points()
            var curve = Path()
            curve.addLines(samples.map { point($0.0, $0.1) })
            context.stroke(curve, with: .color(.white.opacity(0.85)), lineWidth: 1.5)
            if let (x, y) = pivot {
                let p = point(x, y), r: CGFloat = 3.5
                let dot = Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
                context.fill(dot, with: .color(Color.lightsmith))
                context.stroke(dot, with: .color(.black.opacity(0.6)), lineWidth: 1)
            }
        }
        .help("Each tone before the Tone page (across) and after (up); the dot is the pivot's tone, which Contrast leaves where it is; the line, the tone under the pointer on the photo")
    }
}

/// The tone under the pointer on the photo (before the Tone page) as a line across the sketch:
/// apart from it, so the pointer moving doesn't redraw the curve.
private struct FilmToneHoverLine: View {
    @ObservedObject var probe: StudioProbe

    /// The sketch's plot, in a view of `size`.
    static func box(_ size: CGSize) -> CGRect { CGRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5) }

    var body: some View {
        Canvas { context, size in
            guard let hovered = probe.hovered else { return }
            let box = Self.box(size)
            let x = box.minX + CurveChoice.tone(.luma).x(linear: hovered.linear).clamped(to: 0...1) * box.width
            var line = Path()
            line.move(to: CGPoint(x: x, y: box.minY)); line.addLine(to: CGPoint(x: x, y: box.maxY))
            context.stroke(line, with: .color(.white.opacity(0.8)), lineWidth: 1)
        }
        .allowsHitTesting(false)
    }
}

/// The balance wheels (Capture One's Color Balance, Resolve's Offset and Lift/Gamma/Gain): Offset
/// over every tone, then Shadows, Midtones and Highlights, two by two; each one's Luminance,
/// and Balance.
private struct BalanceControls: View {
    @ObservedObject var model: MacEditorModel
    @Binding var grading: ColorGrading
    @Binding var master: ColorGrading.Wheel

    var body: some View {
        Grid(horizontalSpacing: 14, verticalSpacing: 14) {
            GridRow {
                cell("Offset", $master)
                cell("Shadows", $grading.shadows)
            }
            GridRow {
                cell("Midtones", $grading.midtones)
                cell("Highlights", $grading.highlights)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
        SectionHeader("Balance")
        EditSlider("Balance", value: $grading.balance, model: model, display: { v in
            let n = Int((v * 100).rounded())
            return n == 0 ? "0" : String(format: "%+d", n)
        })
        Note("Drag a wheel's puck to tint it (at half the pointer's speed, for precision), or set it exactly with the sliders under it; a double-click clears it. Offset tints every tone alike; Balance moves where shadows end and highlights begin.")
    }

    /// A wheel and, under it, its Hue, Saturation and Luminance as sliders (Capture One's: the
    /// mouse is too coarse for a fine tint).
    private func cell(_ title: String, _ wheel: Binding<ColorGrading.Wheel>) -> some View {
        VStack(spacing: 4) {
            ColourWheel(title: title, wheel: wheel, model: model)
            EditSlider("Hue", value: wheel.hue, range: 0...360, model: model, display: { "\(Int($0.rounded()) % 360)°" })
            EditSlider("Saturation", value: wheel.saturation, range: SliderRange.unit, model: model, track: .saturation)
            EditSlider("Luminance", value: wheel.luminance, model: model)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Temperature and tint as offsets from as shot (temperature in mireds, ±150), and the dropper.
private struct WhiteBalanceControls: View {
    @ObservedObject var model: MacEditorModel

    var body: some View {
        if let source = model.source {
            SectionHeader("White Balance", first: true)
            HStack(spacing: 6) {
                Chip(title: model.pickingNeutral ? "Click something grey" : "Pick Grey", systemImage: "eyedropper",
                     selected: model.pickingNeutral) { model.pickingNeutral.toggle() }
                    .help("Then click something light grey or white in the photo")
                Chip(title: "As Shot") {
                    model.settings.temperature = nil
                    model.settings.tint = nil
                }
                .disabled(model.settings.temperature == nil && model.settings.tint == nil)
            }
            EditSlider("Temperature", value: Binding(
                get: { source.temperatureSlider(source.temperature(of: model.settings)) },
                set: { model.settings.temperature = source.storedTemperature(source.temperature(atSlider: $0)) }),
                       model: model, display: { EditRenderer.Source.kelvinLabel(source.temperature(atSlider: $0)) }, track: .temperature)
            EditSlider(EditControls.tint(source), model: model)
        }
    }
}

/// The eye beside each sharpening slider: the picture as what all sharpening adds
/// (`SharpeningMap`), one switch for all of them. On a RAF on LibRaw only.
private struct SharpeningEye: View {
    @ObservedObject var model: MacEditorModel

    var body: some View {
        if let url = model.source?.url, LibRawBacking.uses(url) { eye }
    }

    private var eye: some View {
        Button { model.showSharpening.toggle() } label: {
            Image(systemName: model.showSharpening ? "eye.fill" : "eye")
                .foregroundStyle(model.showSharpening ? Color.accentColor : .secondary)
        }
        .buttonStyle(.borderless)
        .help(model.showSharpening ? "Show the photo"
              : "Show what sharpening adds (RAW Sharpening, Sharpening and the masks'): grey, with the sharpened edges boosted 10× (best at 100 %)")
    }
}

/// Detail: Texture, Clarity and Sharpening on the whole frame (each mask has its own), Lens
/// Blur (each mask adds to it), then noise reduction and RAW sharpening (RAFs, starting from values tuned for the ISO).
private struct DetailControls: View {
    @ObservedObject var model: MacEditorModel

    var body: some View {
        SectionHeader("Structure", first: true)
        EditSlider(.texture, model: model)
        EditSlider(.clarity, model: model)
        HStack(spacing: 6) {
            EditSlider(.sharpening, model: model)
            SharpeningEye(model: model)
        }
        SectionHeader("Lens")
        // The lens's own shading and distortion taken out: each only for a lens with a profile of it.
        ForEach([EditControl.lensShading, .lensDistortion], id: \.name) { control in
            if EditControls.isAvailable(control, settings: model.settings) { EditSlider(control, model: model) }
        }
        HStack(spacing: 6) {
            EditSlider(.lensBlur, model: model)
            Button { model.showBlurMap.toggle() } label: {
                Image(systemName: model.showBlurMap ? "eye.fill" : "eye")
                    .foregroundStyle(model.showBlurMap ? Color.accentColor : .secondary)
            }
            .buttonStyle(.borderless)
            .help(model.showBlurMap ? "Hide the blur map" : "Show the blur map: what Lens Blur smooths, the more out of focus the bluer")
        }
        SectionHeader("Noise")
        if let tuned = model.source?.tunedNoise {
            slider("Noise Reduction", \.luminance, tuned)
            slider("Color Noise", \.color, tuned)
            // On LibRaw, RAW Sharpening is our capture sharpener, with Capture One's other three
            // controls and an eye showing what it adds.
            if let url = model.source?.url, LibRawBacking.uses(url) {
                HStack(spacing: 6) {
                    slider("RAW Sharpening", \.sharpness, tuned)
                    SharpeningEye(model: model)
                }
                slider("Radius", \.radius, tuned, range: 0.3...2, format: "%.1f px")
                slider("Threshold", \.threshold, tuned, range: 0...10, format: "%.1f")
                slider("Halo Suppression", \.halo, tuned)
            } else {
                slider("RAW Sharpening", \.sharpness, tuned)
            }
            Note("Starts tuned for \(model.source?.iso.map { "ISO \(Int($0))" } ?? "this ISO"). Texture and Sharpening hold back on noisy frames. Click the photo to judge at 100 %.")
        } else {
            Note("This RAW is a DNG: there's no noise reduction or RAW sharpening for it.")
        }
    }

    private func slider(_ title: String, _ path: WritableKeyPath<EditSettings.Noise, Double>, _ tuned: EditSettings.Noise,
                        range: ClosedRange<Double> = 0...1, format: String? = nil) -> some View {
        EditSlider(title, value: Binding(
            get: { (model.settings.noise ?? tuned)[keyPath: path] },
            set: {
                var n = model.settings.noise ?? tuned
                n[keyPath: path] = $0
                model.settings.noise = n
            }), range: range, format: format, defaultValue: tuned[keyPath: path], model: model)
    }
}

/// A panel list's header (Masks, Removals): its name small and grey, then `content` (a Spacer,
/// its Reset and +).
private struct PanelListHeader<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content
        }
    }
}

/// A panel's list (Masks, Removals): bordered, one row selected, as tall as its rows.
private struct PanelList<Item: Identifiable, Row: View>: View where Item.ID == UUID {
    let items: [Item]
    @Binding var selection: UUID?
    @ViewBuilder let row: (Item) -> Row

    static var rowHeight: CGFloat { 26 }

    var body: some View {
        List(selection: $selection) {
            ForEach(items) { item in row(item).tag(item.id) }
        }
        .listStyle(.bordered(alternatesRowBackgrounds: false))
        .frame(height: CGFloat(items.count) * Self.rowHeight + 6)
    }
}

/// A panel list's row: its icon, `title` (and what follows it), then its share of the photo.
private struct PanelListRow<Title: View>: View {
    let systemImage: String
    let share: String
    @ViewBuilder let title: Title

    init(systemImage: String, share: String, @ViewBuilder title: () -> Title) {
        (self.systemImage, self.share, self.title) = (systemImage, share, title())
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage).frame(width: 18).foregroundStyle(.secondary)
            title
            Spacer(minLength: 4)
            Text(share).font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

/// Masks (docs/MASKS-PLAN.md M3, and its Masks panel): the edit's mask layers as a list, in the
/// Masks tool's fixed order (`MaskRegion.toolOrder`; People is the person, their skin and Face
/// Enhance as one), each with what it covers; + adds a mask found in the photo, an object or a
/// drawn one, and a right-click renames, inverts, duplicates, regenerates or deletes one. Under
/// it, the selected one's Selection strip (what it's made of), then its sliders in groups, and
/// for People, Face.
private struct MaskControls: View {
    @ObservedObject var model: MacEditorModel
    @State private var renaming: MaskItem?

    var body: some View {
        let items = model.settings.listedMaskItems
        let selected = model.selectedItem
        PanelListHeader("Masks") {
            if model.masks.isFinding || model.regeneratingMasks || model.measuringRemovalMasks {
                ProgressView().controlSize(.mini)
                Text("Finding masks…").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            // Not while the masks are being found: there's nothing to reset yet.
            if selected != nil, !model.masks.isFinding {
                ResetButton(name: model.resetName, enabled: model.canReset) { model.resetTool() }
            }
            Menu {
                AddRegionItems(model: model, action: model.addMask)
            } label: {
                Image(systemName: "plus")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(model.readOnly)
            .help("Add a mask found in this photo, select an object in it, or draw one: a gradient or a brush")
        }
        if items.isEmpty {
            if !model.masks.isFinding {
                Text(model.addableRegions.isEmpty ? "No masks found in this photo: + draws one" : "Add a mask with +")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else {
            PanelList(items: items, selection: Binding(get: { selected?.id }, set: { id in if let id { model.selectedMask = id } }),
                      row: row)
                .disabled(model.readOnly)
                .renameMaskAlert($renaming) { model.renameMask($0, to: $1) }
        }
        if let note = note(selected) {
            Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        if let selected {
            Group {
                SelectionStrip(model: model, item: selected)
                    .padding(.top, 6)
                ForEach(selected.layers) { layer in MaskSliders(model: model, layer: layer) }
            }
            .disabled(!model.isAvailable(selected))
        }
    }

    private func row(_ item: MaskItem) -> some View {
        PanelListRow(systemImage: item.systemImage, share: coverage(item)) {
            Text(item.title).lineLimit(1)
            if model.isAdjusted(.mask(item.id)) {
                Circle().fill(Color.accentColor).frame(width: 5, height: 5)
            }
        }
        .contextMenu {
            Button("Rename…") { renaming = item }
            Button(item.main.inverted ? "Don't Invert" : "Invert") { model.invertMask(item) }
            Button("Duplicate") { model.duplicateMask(item) }
            Divider()
            Button("Delete") { model.deleteMask(item) }
        }
    }

    private func coverage(_ item: MaskItem) -> String {
        model.masks.masks?.coverageText(of: item) ?? ""
    }

    /// Said under the list only when there's something wrong: the masks weren't found, or the
    /// selected one can't be adjusted (not in this photo, or the scene model failed).
    private func note(_ item: MaskItem?) -> String? {
        switch model.masks {
        case .failed: return "Couldn't find masks"
        case .found(let masks):
            guard let item, !model.isAvailable(item) else { return nil }
            return masks.summary(of: item)
        default: return nil
        }
    }
}

/// The selected mask's Selection strip (docs/MASKS-PLAN.md, Masks panel): closed, one line
/// summing up what it's made of ("Sky − Person", a dot when a part's edge is changed), the eye
/// that shows it on the picture, and Edit. Open (`MacEditorModel.selectionOpen`, the mask shown
/// meanwhile): its parts, its own first then each one added or subtracted, the picked one with
/// its controls under it (its edge, a brush's or gradient's), then Add and Subtract. People shows
/// the person's edge only.
private struct SelectionStrip: View {
    @ObservedObject var model: MacEditorModel
    let item: MaskItem

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            header
            if model.selectionOpen { parts }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            if model.selectionOpen { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.12)) }
        }
    }

    /// Closed: what it's made of, the eye, Edit; open: Selection, the eye, Done. Clicking it
    /// opens or closes it.
    private var header: some View {
        let open = model.selectionOpen
        return HStack(spacing: 6) {
            Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            if open {
                Text("Selection").fontWeight(.semibold)
            } else {
                Text(summary).lineLimit(1).truncationMode(.middle)
                if item.main.selections.contains(where: \.edgeChanged) { Self.edgeDot }
            }
            Spacer(minLength: 4)
            eye
            Text(open ? "Done" : "Edit").foregroundStyle(Color.accentColor)
        }
        .font(.callout)
        .contentShape(Rectangle())
        .onTapGesture { model.selectionOpen.toggle() }
        .help(open ? "Close the selection" : "What this mask is made of: click to change it")
    }

    /// The open strip's parts, then Add and Subtract.
    @ViewBuilder private var parts: some View {
        Group {
            let selections = item.main.selections
            let picked = model.edgeSelection(of: item)
            ForEach(Array(selections.enumerated()), id: \.element.id) { i, selection in
                part(selection, first: i == 0, picked: selection.id == picked.id, combined: selections.count > 1)
            }
            HStack(spacing: 6) {
                ForEach([MaskSelection.Mode.add, .subtract], id: \.self) { mode in
                    Menu {
                        AddRegionItems(model: model) { model.addSelection($0, mode: mode, to: item) }
                    } label: {
                        Label(mode.title, systemImage: mode == .add ? "plus" : "minus")
                    }
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .controlSize(.small)
                    .help(mode == .add ? "Add to this mask another mask found in this photo, an object, a gradient or a brush"
                          : "Take out of this mask another mask found in this photo, an object, a gradient or a brush")
                }
            }
            .padding(.top, 4)
        }
        .disabled(model.readOnly)
    }

    /// The eye: the mask shown on the picture or not.
    private var eye: some View {
        Button { model.showMask.toggle() } label: {
            Image(systemName: model.showMask ? "eye.fill" : "eye")
                .foregroundStyle(model.showMask ? Color.accentColor : .secondary)
        }
        .buttonStyle(.borderless)
        .help(model.showMask ? "Hide the mask on the picture" : "Show the mask on the picture")
    }

    /// A part's line (+ / − but for the first, its icon and title, inverted or not, the edge dot, its ⋯), and
    /// when it's picked (or the only one), its controls under it. Clicking the line picks it.
    @ViewBuilder private func part(_ selection: MaskSelection, first: Bool, picked: Bool, combined: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                // The mask's own part starts the line; those after it, their + / − first.
                if !first {
                    Image(systemName: selection.mode.systemImage)
                        .frame(width: 16).foregroundStyle(.secondary)
                        .help(selection.mode.help)
                }
                Image(systemName: selection.region.systemImage).frame(width: 18).foregroundStyle(.secondary)
                Text(selection.title).lineLimit(1).fontWeight(picked && combined ? .semibold : .regular)
                // Inverted (from its menu): said after its name.
                if selection.inverted {
                    Image(systemName: "circle.lefthalf.filled").font(.caption).foregroundStyle(.secondary)
                        .help("Inverted: everything outside it")
                }
                if selection.edgeChanged { Self.edgeDot }
                Spacer(minLength: 4)
                Menu { MaskPartActions(model: model, selection: selection, item: item, first: first) } label: {
                    Image(systemName: "ellipsis.circle").foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("\(selection.title)'s actions")
            }
            .contentShape(Rectangle())
            .onTapGesture { model.selectedSelection = selection.id }
            .contextMenu { MaskPartActions(model: model, selection: selection, item: item, first: first) }
            if picked { controls(selection).padding(.leading, combined ? 22 : 0) }
        }
        .padding(.horizontal, 4).padding(.vertical, 3)
        .background(picked && combined ? Color.white.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    /// A part's own controls: its edge (Choke, Feather; an object's Select Again), a brush's,
    /// a radial gradient's Feather, a linear one's hint.
    @ViewBuilder private func controls(_ selection: MaskSelection) -> some View {
        switch selection.source {
        case .gradient(.radial(let ellipse)):
            // A radial gradient's own softness; a linear one's is its handles' spacing.
            EditSlider("Feather", value: Binding(
                get: { ellipse.feather },
                set: { v in
                    var e = ellipse
                    e.feather = v
                    model.setGradient(.radial(e), layer: item.id, selection: selection.id)
                }), range: 0...1, model: model)
        case .gradient(.linear):
            Text("Drag its handles on the picture; the farther apart, the softer.")
                .font(.caption).foregroundStyle(.secondary)
        case .brush:
            HStack(spacing: 6) {
                Picker("Brush", selection: $model.brushErases) {
                    Text("Paint").tag(false)
                    Text("Erase").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Button("Undo Stroke", systemImage: "arrow.uturn.backward") { model.undoStroke() }
                    .labelStyle(.iconOnly)
                    .disabled(!model.canUndoStroke)
                    .help("Undo the last stroke")
                Button("Redo Stroke", systemImage: "arrow.uturn.forward") { model.redoStroke() }
                    .labelStyle(.iconOnly)
                    .disabled(!model.canRedoStroke)
                    .help("Redo the stroke undone")
            }
            EditSlider("Size", value: $model.brushSize, range: MaskBrush.sizes, defaultValue: MaskBrush.sizeDefault, model: model, display: MaskBrush.sizeText)
            EditSlider("Feather", value: $model.brushFeather, range: 0...1, defaultValue: MaskBrush.featherDefault, model: model)
            Text("Drag over the picture to paint; hold ⌥ to do the opposite. [ and ] change the size, ⇧[ and ⇧] the feather.")
                .font(.caption).foregroundStyle(.secondary)
        case .selected:
            edge(selection)
            if model.isSelectingObject {
                Text("Selecting on the picture: Done or Return when it's right.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if model.canSmartSelect {
                Button("Select Again") { model.selectAgain() }
                    .controlSize(.small)
                    .disabled(model.matting)
                    .help("Click or paint on the picture to change what's selected")
            } else {
                Text("Selecting needs macOS 27.").font(.caption).foregroundStyle(.secondary)
            }
        case .auto:
            edge(selection)
        }
    }

    @ViewBuilder private func edge(_ selection: MaskSelection) -> some View {
        EditSlider("Choke", value: $model.settings[steps: item.id, selection: selection.id].choke, model: model)
        EditSlider("Feather", value: $model.settings[steps: item.id, selection: selection.id].feather, range: 0...1, model: model)
    }

    /// What it's made of, in a line: "Sky − People".
    private var summary: String { item.selectionSummary }

    private static var edgeDot: some View {
        Circle().fill(Color.yellow).frame(width: 5, height: 5).help("Its edge is changed")
    }
}

/// What a mask or a mask's part can be made from, for the Masks list's + and the Selection
/// strip's Add and Subtract: the masks found in this photo, an object, a drawn one.
private struct AddRegionItems: View {
    @ObservedObject var model: MacEditorModel
    let action: (MaskRegion) -> Void

    var body: some View {
        Section("Found in This Photo") { RegionButtons(regions: model.addableRegions, action: action) }
        if model.canSmartSelect {
            Section { Button("Select Object…", systemImage: MaskRegion.selected.systemImage) { action(.selected) } }
        }
        Section("Draw") { RegionButtons(regions: MaskRegion.drawn, action: action) }
    }
}

/// A menu's buttons, one per region (its title and icon).
private struct RegionButtons: View {
    let regions: [MaskRegion]
    let action: (MaskRegion) -> Void

    var body: some View {
        ForEach(regions, id: \.self) { region in
            Button(region.title, systemImage: region.systemImage) { action(region) }
        }
    }
}

private extension MaskSelection.Mode {
    var help: String {
        switch self {
        case .add: return "Added"
        case .subtract: return "Subtracted"
        case .intersect: return "Only where both are"
        }
    }
}

/// One layer's sliders, in its region's sections (`MaskRegion.sliderSections`, shared by both
/// editors), then its own colour tools (`MaskRegion.hasColorTools`) under a Color Tools
/// disclosure (a dot when they have edits): opened, tabs for its ranges and its wheels
/// (`MacEditorModel.maskColorPage`).
private struct MaskSliders: View {
    @ObservedObject var model: MacEditorModel
    let layer: Mask
    private var region: MaskRegion { layer.region }

    var body: some View {
        ForEach(region.sliderSections, id: \.title) { section in
            SectionHeader(section.title)
            ForEach(section.sliders, id: \.self) { kind in
                MaskSliderRow(model: model, kind: kind, region: region, value: $model.settings[layer: layer.id][dynamicMember: kind.keyPath])
            }
        }
        if region.hasColorTools {
            let adjustments = $model.settings[layer: layer.id]
            let edited = { (page: MaskColorPage) in model.isAdjusted(.maskColor(layer.id, page)) }
            let open = model.maskColorPage != nil
            Button {
                withAnimation(.easeOut(duration: 0.15)) { model.maskColorPage = open ? nil : .ranges }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                    Text("COLOR TOOLS").font(.caption.weight(.semibold)).tracking(0.8)
                    if !open, model.isAdjusted(.maskColor(layer.id, nil)) {
                        Circle().fill(Color.lightsmith).frame(width: 5, height: 5)
                    }
                    Spacer()
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 14)
            .help(open ? "Hide the mask's ranges and wheels" : "The mask's own colour ranges and wheels")
            if let page = model.maskColorPage {
                TabBar {
                    HStack(spacing: 2) {
                        ForEach(MaskColorPage.allCases) { p in
                            PageTab(title: p.rawValue, selected: page == p, dot: edited(p)) { model.maskColorPage = p }
                        }
                    }
                }
                switch page {
                case .ranges: StudioRangesPage(model: model)
                case .wheels: BalanceControls(model: model, grading: adjustments.colorGrading, master: adjustments.colorStudio.master)
                }
            }
        }
    }

}

/// One mask slider: a layer's, or Portrait's Person's or Skin's (`title` in place of its own name).
private struct MaskSliderRow: View {
    @ObservedObject var model: MacEditorModel
    let kind: MaskSlider
    let region: MaskRegion
    let value: Binding<Double>
    var title: String?
    /// Where a double-click puts it back: a Portrait person's is All's value.
    var defaultValue: Double = 0

    var body: some View {
        switch kind {
        case .exposure:
            EditSlider(title ?? "Exposure", value: value, range: region.exposureRange, format: "%+.2f EV", defaultValue: defaultValue, model: model)
        case .temperature:
            EditSlider("Temperature", value: value, defaultValue: defaultValue, model: model, display: { v in
                model.source?.regionTemperatureLabel(slider: v, edit: model.settings.temperature) ?? EditRenderer.Source.tintLabel(v)
            }, track: kind.track)
        case .tint:
            EditSlider("Tint", value: value, defaultValue: defaultValue, model: model, display: EditRenderer.Source.tintLabel, track: kind.track)
        case .lensBlur: EditSlider("Lens Blur", value: value, model: model)
        case .uniformity: EditSlider("Uniformity", value: value, range: 0...1, defaultValue: defaultValue, model: model)
        case .sharpening:
            HStack(spacing: 6) {
                EditSlider("Sharpening", value: value, model: model)
                SharpeningEye(model: model)
            }
        default: EditSlider(title ?? kind.title, value: value, defaultValue: defaultValue, model: model, track: kind.track)
        }
    }
}

/// Portrait (docs/PORTRAIT-PLAN.md): everyone in the photo at once, or one person
/// (docs/PER-PERSON-PLAN.md). Person and Skin are the person and skin layers (`settings[.person]`,
/// `[.skin]`; moving one adds them); Face, Eyes, Mouth and Hair are Face Enhance, on each face.
/// With a person selected in the strip, the sliders are theirs: All's value until moved, a
/// double-click back to it.
private struct PortraitControls: View {
    @ObservedObject var model: MacEditorModel

    var body: some View {
        let people = model.portraitHasPeople, faces = model.portraitHasFaces
        let shown = model.portraitFaces
        let person = model.portraitSelected(in: shown)?.key
        if model.masks.isFinding {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Finding people…").font(.caption).foregroundStyle(.secondary)
            }
        } else if model.masks.masks != nil, !people, !faces {
            Note("No people found in this photo.")
        } else if model.masks.masks != nil {
            HStack(spacing: 6) {
                if shown.isEmpty {
                    // Faces with no one's share of the people to tell: All alone.
                    Text(faces ? "Everyone" : "No faces").font(.callout).foregroundStyle(.secondary)
                } else {
                    FacesStrip(picture: model.picture, dragging: model.dragging, faces: shown, selected: model.portraitPerson,
                               select: { model.portraitPerson = $0 }, reset: { model.resetPortraitPerson($0) })
                }
                Spacer(minLength: 0)
                Button { model.showPortrait.toggle() } label: {
                    Image(systemName: model.showPortrait ? "eye.fill" : "eye")
                        .foregroundStyle(model.showPortrait ? Color.accentColor : .secondary)
                }
                .buttonStyle(.borderless)
                .help(model.showPortrait ? "Hide what was found"
                      : person == nil ? "Show what was found: the person, their skin and each face's parts"
                      : "Show what was found for this person: their body, skin and face")
            }
            if person != nil, !model.portraitSplitReady {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Finding people…").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        // A person's sliders wait for their share of the people.
        let ready = person == nil || model.portraitSplitReady
        ForEach(PortraitSection.allCases) { section in
            Group {
                SectionHeader(section.rawValue, dot: person != nil && model.isAdjusted(section.scope(person: person)))
                ForEach(section.sliders(in: model.settings, person: person), id: \.self) { slider($0, person: person) }
            }
            .disabled((section.isPeople ? !people : !faces) || !ready)
        }
    }

    @ViewBuilder private func slider(_ slider: PortraitSection.Slider, person: FaceKey?) -> some View {
        // All's value is a person's default: their reset goes back to it.
        let v = slider.value(in: $model.settings, person: person)
        Group {
            switch slider {
            case let .layer(region, kind, title):
                MaskSliderRow(model: model, kind: kind, region: region, value: v.value, title: title, defaultValue: v.default)
            case .face:
                EditSlider(slider.faceTitle ?? "", value: v.value, range: SliderRange.unit, defaultValue: v.default, model: model)
            }
        }
        .environment(\.sliderTitleAccent, PortraitSection.scope(slider, person: person).map(model.isAdjusted) ?? false)
    }
}

/// Portrait's strip, redrawn with the preview (the rest of the panel isn't).
private struct FacesStrip: View {
    @ObservedObject var picture: MacEditorPicture
    let dragging: Bool
    let faces: [PortraitFace]
    let selected: Int?
    let select: (Int?) -> Void
    let reset: (Int) -> Void

    var body: some View {
        // Equatable: the zoomed area's and Before's updates leave it as it is.
        PortraitStrip(picture: picture.preview, hold: dragging, faces: faces, selected: selected, select: select, reset: reset)
            .equatable()
    }
}

/// Crop: the aspects, then Rotation (Rotate, Flip, Straighten, Vertical, Horizontal).
private struct CropControls: View {
    @ObservedObject var model: MacEditorModel

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(CropAspect.allCases) { aspect in
                Chip(title: aspect.label, selected: model.aspect == aspect) { model.setAspect(aspect) }
            }
            if model.aspect.ratio != nil, model.aspect != .square {
                Chip(title: "Swap", systemImage: "rectangle.portrait.rotate") { model.swapCropOrientation() }
                    .help("Portrait or landscape")
            }
        }
        SectionHeader("Rotation")
        HStack(spacing: 6) {
            Chip(title: "Rotate", systemImage: "rotate.left") { model.rotateLeft() }
            Chip(title: "Flip", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") { model.mirror() }
        }
        // A fine grid over the picture while any of these drags (`CropGrid`).
        EditSlider(.straighten, model: model, onEditing: { model.straightening = $0 })
        EditSlider(.vertical, model: model, onEditing: { model.straightening = $0 })
        EditSlider(.horizontal, model: model, onEditing: { model.straightening = $0 })
        Note("Drag the frame's corners or inside it. ↵ or Done keeps the crop; Esc or Cancel puts it back.")
    }
}

/// Remove (docs/REMOVE-PLAN.md): the brush's Size and Feather when brushing; the removals as a
/// list, as Masks lists masks, each with its share of the photo. Selecting one outlines its area
/// on the picture and shows its eye (shown or not, to compare), Fill Again and Delete under the
/// list (its right-click menu has them too); ＋, or none selected, marks a new one.
private struct RemoveControls: View {
    @ObservedObject var model: MacEditorModel

    var body: some View {
        if model.isRemoving, model.removeMarking == .brush {
            EditSlider("Size", value: $model.brushSize, range: MaskBrush.sizes, defaultValue: MaskBrush.sizeDefault, model: model, display: MaskBrush.sizeText)
            EditSlider("Feather", value: $model.brushFeather, range: 0...1, defaultValue: MaskBrush.featherDefault, model: model)
            Note("Paint over what to remove; hold ⌥ to do the opposite. [ and ] change the size, ⇧[ and ⇧] the feather.")
        } else if model.isRemoving {
            Note("Click the thing to remove, paint over it, or circle it. Add takes in more (its shadow); Subtract leaves out.")
        }
        let removals = model.settings.removals
        PanelListHeader("Removals") {
            Spacer()
            Button { model.selectedRemoval = nil } label: { Image(systemName: "plus") }
                .buttonStyle(.borderless)
                .disabled(model.selectedRemoval == nil || model.readOnly)
                .help("Mark a new one")
        }
        .padding(.top, 6)
        if removals.isEmpty {
            Note("None yet.")
        } else {
            PanelList(items: removals, selection: $model.selectedRemoval) { removal in
                row(removal, number: (removals.firstIndex { $0.id == removal.id } ?? 0) + 1)
            }
            if let removal = removals.first(where: { $0.id == model.selectedRemoval }) {
                HStack(spacing: 8) {
                    Button { model.toggleShown(removal) } label: {
                        Label(removal.shown ? "Shown" : "Hidden", systemImage: removal.shown ? "eye" : "eye.slash")
                    }
                    .help(removal.shown ? "Hide it, to compare" : "Show it")
                    if model.filling == removal.id {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Fill Again") { model.fillAgain(removal) }
                            .disabled(model.filling != nil || model.readOnly)
                            .help("Fill it anew over the picture as it is now")
                    }
                    Spacer()
                    Button("Delete", role: .destructive) { model.deleteRemoval(removal) }
                        .disabled(model.readOnly)
                        .help("Delete this removal")
                }
                .controlSize(.small)
                Note("Its area is outlined on the picture. To change it, delete it and mark it again.")
            }
        }
    }

    private func row(_ removal: Removal, number: Int) -> some View {
        PanelListRow(systemImage: removal.kind.systemImage, share: model.coverageText(removal)) {
            Text("\(removal.kind.title) \(number)")
                .foregroundStyle(removal.shown ? .primary : .secondary)
            if !removal.shown {
                Image(systemName: "eye.slash").font(.caption).foregroundStyle(.secondary)
            }
            if removal.patch == nil {
                Text("Not filled").font(.caption).foregroundStyle(.secondary)
            }
            if model.filling == removal.id { ProgressView().controlSize(.mini) }
        }
        .contextMenu {
            Button(removal.shown ? "Hide" : "Show") { model.toggleShown(removal) }
            Button("Fill Again") { model.fillAgain(removal) }
                .disabled(model.filling != nil || model.readOnly)
            Divider()
            Button("Delete") { model.deleteRemoval(removal) }
                .disabled(model.readOnly)
        }
    }
}

/// A colour wheel (laid out as the vectorscope, `WheelPaint`): drag to move its puck, from where
/// it is, at half the pointer's speed; the centre holds at none, the rim stops it. Double-click
/// clears it. An open hand over it (a press anywhere grabs the puck), closed while dragging.
struct ColourWheel: View {
    let title: String
    @Binding var wheel: ColorGrading.Wheel
    @ObservedObject var model: MacEditorModel
    @State private var id = UUID()
    /// The puck's place when the drag began (in radii, past the centre's hold).
    @State private var grabbed: CGPoint?
    @State private var hovering = false
    private static let hold = 0.06

    var body: some View {
        VStack(spacing: 4) {
            Text(title).font(.caption)
            GeometryReader { geo in
                let r = min(geo.size.width, geo.size.height) / 2
                let puck = WheelPaint.offset(wheel)
                ZStack {
                    Circle().fill(AngularGradient(colors: WheelPaint.hues, center: .center))
                    Circle().fill(RadialGradient(colors: [Color(white: 0.55), Color(white: 0.55).opacity(0)],
                                                 center: .center, startRadius: 0, endRadius: r))
                    Circle().strokeBorder(Color.primary.opacity(0.35), lineWidth: 1)
                    Circle().strokeBorder(Color.white, lineWidth: 2)
                        .background(Circle().fill(Color.black.opacity(0.2)))
                        .frame(width: 12, height: 12)
                        .offset(x: puck.x * r, y: puck.y * r)
                }
                .frame(width: r * 2, height: r * 2)
                .contentShape(Circle())
                .onHover { inside in
                    hovering = inside
                    if grabbed == nil { (inside ? NSCursor.openHand : NSCursor.arrow).set() }
                }
                .onDisappear { if hovering || grabbed != nil { NSCursor.arrow.set() } }
                .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                    if model.activeControl != id { model.setDragging(id); NSCursor.closedHand.set() }
                    let hold = Self.hold
                    if grabbed == nil {
                        let s = wheel.saturation, k = s > 0.001 ? (hold + s * (1 - hold)) / s : 0
                        grabbed = CGPoint(x: puck.x * k, y: puck.y * k)
                    }
                    guard let from = grabbed else { return }
                    let p = CGPoint(x: from.x + g.translation.width / r * WheelPaint.dragSpeed,
                                    y: from.y + g.translation.height / r * WheelPaint.dragSpeed)
                    let d = hypot(p.x, p.y)
                    var w = wheel
                    if d <= hold {
                        w.saturation = 0
                    } else {
                        w.saturation = min((d - hold) / (1 - hold), 1)
                        w.hue = WheelPaint.hue(at: p)
                    }
                    if w != wheel { wheel = w }
                }.onEnded { _ in
                    grabbed = nil
                    model.setDragging(nil)
                    (hovering ? NSCursor.openHand : NSCursor.arrow).set()
                })
                .onTapGesture(count: 2) { wheel.saturation = 0 }
            }
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: .infinity)
            Text(wheel.hasTint ? "\(Int(wheel.hue.rounded()) % 360)° · \(Int((wheel.saturation * 100).rounded()))" : "—")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

