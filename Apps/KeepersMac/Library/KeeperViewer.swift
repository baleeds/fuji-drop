import AppKit
import FujiDropKit
import SwiftUI

/// One keeper, large (docs/DESKTOP-PLAN.md › Library): ← → page through everything the
/// sidebar shows (All Keepers: every keeper), Esc goes back to the grid. Below: a line with the
/// date, the camera's settings and the original's status, then the film strip (moments, and the
/// shown keeper's variants).
struct KeeperViewer: View {
    @ObservedObject var model: MacLibraryModel
    let keeper: LibraryListing.Keeper
    let export: ([ExportTarget]) -> Void
    @FocusState private var focused: Bool
    @State private var renaming: LibraryListing.VariantEntry?
    @State private var newName = ""
    @State private var confirmDelete: DeleteRequest?

    private enum DeleteRequest: Identifiable {
        case variant(LibraryListing.VariantEntry), keeper
        var id: String {
            switch self {
            case .variant(let v): return v.id.uuidString
            case .keeper: return "keeper"
            }
        }
    }

    private var shown: LibraryListing.VariantEntry? {
        keeper.variants.first { $0.id == model.openVariant } ?? keeper.main
    }

    var body: some View {
        VStack(spacing: 0) {
            // The window's own background, not black: black ran under the translucent sidebar.
            ZStack {
                PreviewImage(entry: shown, pixels: Self.pixels, contentMode: .fit)
                    .padding(8)
                    .contextMenu { if let shown { menu(shown) } }
                    .task(id: keeper.id) { await preloadNeighbours() }
                pagingButtons
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // The photo's details right under it, then the strip.
            infoLine
            Divider()
            FilmStrip(days: model.shownDays, keepers: model.listing.keepers,
                      current: keeper.id, currentVariant: shown?.id,
                      selectKeeper: { model.openKeeper($0) }, selectVariant: { model.openVariant = $0 }, menu: menu)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.leftArrow) { model.page(-1); return .handled }
        .onKeyPress(.rightArrow) { model.page(1); return .handled }
        .onKeyPress(.escape) { model.closeViewer(); return .handled }
        .onKeyPress(characters: .init(charactersIn: "e"), phases: .down) { press in
            guard press.modifiers.isEmpty else { return .ignored }
            model.editing = true
            return .handled
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("Back", systemImage: "chevron.backward") { model.closeViewer() }
                    .help("Back to the Library (Esc)")
            }

        }
        .alert("Rename Variant", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") {
                if let renaming { model.renameVariant(renaming.id, of: keeper.id, to: newName) }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                            presenting: confirmDelete) { request in
            Button("Delete", role: .destructive) {
                switch request {
                case .variant(let v): model.deleteVariant(v.id, of: keeper.id)
                case .keeper: model.deleteKeeper(keeper.id)
                }
            }
        } message: { request in
            switch request {
            case .variant: Text("It's deleted on every device. Files you exported stay where you put them.")
            case .keeper: Text("Its original and every variant are deleted on every device. Files you exported stay where you put them.")
            }
        }
    }

    private static let pixels = 1920

    /// The keepers either side, decoded while this one is looked at, so ← → don't flash.
    /// Moving on cancels what hasn't started.
    private func preloadNeighbours() async {
        func main(_ step: Int) -> LibraryListing.VariantEntry? {
            model.neighbour(of: keeper.id, step: step).flatMap { model.listing.keepers[$0]?.main }
        }
        async let next: Void = PreviewImage.preload(main(1), pixels: Self.pixels)
        async let previous: Void = PreviewImage.preload(main(-1), pixels: Self.pixels)
        _ = await (next, previous)
    }

    private var deleteTitle: String {
        switch confirmDelete {
        case .variant(let v)?: return "Delete “\(v.name)”?"
        default: return "Delete \(keeper.name)?"
        }
    }

    private var pagingButtons: some View {
        let i = model.position(of: keeper.id) ?? 0
        return HStack {
            Button { model.page(-1) } label: { Image(systemName: "chevron.left").font(.title) }
                .disabled(i == 0)
            Spacer()
            Button { model.page(1) } label: { Image(systemName: "chevron.right").font(.title) }
                .disabled(i >= model.pageOrder.count - 1)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
    }

    @ViewBuilder private func menu(_ variant: LibraryListing.VariantEntry) -> some View {
        Button("Edit") { model.openVariant = variant.id; model.edit(keeper.id) }
        Button("Export…") { export([ExportTarget(key: keeper.id, variant: variant.id)]) }
        Divider()
        Button("Rename…") { newName = variant.name; renaming = variant }
        Button("Make Main") { model.makeMain(variant.id, of: keeper.id) }.disabled(variant.isMain)
        Divider()
        if keeper.variants.count > 1 {
            Button("Delete Variant…", role: .destructive) { confirmDelete = .variant(variant) }
        }
        Button("Delete Keeper…", role: .destructive) { confirmDelete = .keeper }
    }

    private var infoLine: some View {
        HStack(spacing: 14) {
            if let date = keeper.date { Text(date.formatted(date: .abbreviated, time: .shortened)) }
            if keeper.variants.count == 1, let shown {
                HStack(spacing: 3) {
                    Text(shown.name)
                    ExportMark(state: shown.state)
                }
                .contextMenu { menu(shown) }
            }
            if let camera = keeper.camera.map(Self.cameraLine), !camera.isEmpty { Text(camera) }
            Spacer()
            originalStatus
            Button { model.edit(keeper.id) } label: { Label("Edit", systemImage: "slider.horizontal.3") }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("Edit this photo, then the rest of its day (E)")
            if let i = model.position(of: keeper.id) { Text("\(i + 1) of \(model.pageOrder.count)").monospacedDigit() }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    @ViewBuilder private var originalStatus: some View {
        switch keeper.originalStatus {
        case .onDevice: EmptyView()
        case .inCloud: Label("Original in the cloud", systemImage: "icloud").help("Exporting full size downloads it first")
        case .waitingToUpload: Label("Original uploading", systemImage: "arrow.up.circle")
        case .notArrivedYet: Label("Original on its way", systemImage: "clock")
        case .missing:
            HStack(spacing: 6) {
                Label("Original missing", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Button("Find Original…", action: findOriginal)
            }
        }
    }

    private func findOriginal() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Find the original of \(keeper.name)."
        panel.prompt = "Use This File"
        if panel.runModal() == .OK, let url = panel.url { model.relink(keeper.id, to: url) }
    }

    /// "X-T1 · 35 mm · f/2 · 1/250 s · ISO 400".
    static func cameraLine(_ c: CameraInfo) -> String {
        var parts: [String] = []
        if let model = c.model { parts.append(model) }
        if let f = c.focalLength { parts.append("\(Int(f.rounded())) mm") }
        if let a = c.aperture { parts.append("f/" + a.formatted(.number.precision(.fractionLength(0...1)))) }
        if let t = c.exposureTime {
            parts.append(t >= 1 ? "\(t.formatted(.number.precision(.fractionLength(0...1)))) s" : "1/\(Int((1 / t).rounded())) s")
        }
        if let iso = c.iso { parts.append("ISO \(iso)") }
        return parts.joined(separator: " · ")
    }
}

/// The keepers the viewer pages through, in one strip moment by moment (a small gap between
/// moments, a wider one between days), kept centred on the one shown, like the iPhone's day
/// strip. The keeper shown opens into its variants when it has several: click one to show it,
/// right-click to rename, make main or delete. Other keepers with variants carry a stack count.
struct FilmStrip<Menu: View>: View {
    let days: [LibraryListing.Day]
    let keepers: [String: LibraryListing.Keeper]
    let current: String
    let currentVariant: UUID?
    let selectKeeper: (String) -> Void
    let selectVariant: (UUID) -> Void
    @ViewBuilder let menu: (LibraryListing.VariantEntry) -> Menu

    private static var cell: CGFloat { 64 }
    /// One height whether or not the keeper shown opens into its variants (thumbnail, name),
    /// so the photo above doesn't resize while paging.
    private static var height: CGFloat { 104 }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(alignment: .center, spacing: 0) {
                    ForEach(days) { day in
                        ForEach(Array(day.moments.enumerated()), id: \.element.first) { index, moment in
                            HStack(alignment: .center, spacing: 3) {
                                ForEach(moment, id: \.self) { id in
                                    let variants = keepers[id]?.variants ?? []
                                    Group {
                                        if id == current, variants.count > 1 { variantGroup(variants) } else { frame(id) }
                                    }
                                    .id(id)
                                }
                            }
                            // A small gap between moments, a wider one before each day.
                            .padding(.leading, index == 0 ? 28 : 12)
                        }
                    }
                }
                .padding(.trailing, 12)
            }
            .scrollIndicators(.never)
            .frame(height: Self.height)
            .onAppear { proxy.scrollTo(current, anchor: .center) }
            .onChange(of: current) { withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(current, anchor: .center) } }
        }
    }

    /// A square thumbnail, outlined when it's the one shown.
    private func thumb(_ entry: LibraryListing.VariantEntry?, highlighted: Bool) -> some View {
        PreviewImage(entry: entry, pixels: 256)
            .frame(width: Self.cell, height: Self.cell)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay {
                if highlighted { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 2.5) }
            }
    }

    private func frame(_ id: String) -> some View {
        let keeper = keepers[id]
        let variants = keeper?.variants.count ?? 0
        return thumb(keeper?.main, highlighted: id == current)
            .overlay(alignment: .bottomTrailing) {
                if variants > 1 {
                    StackCount(count: variants, compact: true)
                } else if let state = keeper?.main?.state, state != .never {
                    ExportMark(state: state).modifier(Badge(compact: true))
                }
            }
            .overlay(alignment: .bottomLeading) {
                if keeper?.originalStatus == .missing {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2).foregroundStyle(.yellow)
                        .shadow(color: .black.opacity(0.6), radius: 2)
                        .padding(3)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { selectKeeper(id) }
            .help([keeper?.name, keeper?.date?.formatted(date: .omitted, time: .shortened)].compactMap { $0 }.joined(separator: " · "))
    }

    private func variantGroup(_ variants: [LibraryListing.VariantEntry]) -> some View {
        HStack(alignment: .top, spacing: 6) {
            ForEach(variants) { v in
                VStack(spacing: 3) {
                    thumb(v, highlighted: v.id == currentVariant)
                    HStack(spacing: 2) {
                        if v.isMain { Image(systemName: "star.fill").font(.system(size: 7)) }
                        Text(v.name).lineLimit(1)
                        ExportMark(state: v.state)
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(v.id == currentVariant ? .primary : .secondary)
                    .frame(maxWidth: Self.cell)
                }
                .contentShape(Rectangle())
                .onTapGesture { selectVariant(v.id) }
                .contextMenu { menu(v) }
            }
        }
        .padding(4)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }
}
