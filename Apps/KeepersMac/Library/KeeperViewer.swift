import AppKit
import FujiDropKit
import SwiftUI

/// One keeper, large (docs/DESKTOP-PLAN.md › Library): ← → page through its day, Esc goes back
/// to the grid. Below: its variants (click to show; rename, make main, delete), then a line with
/// the original's status and the camera's settings.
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
            ZStack {
                Color.black
                PreviewImage(entry: shown, pixels: 1920, contentMode: .fit)
                    .background(Color.black)
                pagingButtons
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            VariantStrip(keeper: keeper, shown: shown?.id, select: { model.openVariant = $0 }, menu: menu)
            Divider()
            infoLine
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.leftArrow) { model.page(-1); return .handled }
        .onKeyPress(.rightArrow) { model.page(1); return .handled }
        .onKeyPress(.escape) { model.closeViewer(); return .handled }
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

    private var deleteTitle: String {
        switch confirmDelete {
        case .variant(let v)?: return "Delete “\(v.name)”?"
        default: return "Delete \(keeper.name)?"
        }
    }

    private var pagingButtons: some View {
        let order = model.pageOrder
        let i = order.firstIndex(of: keeper.id) ?? 0
        return HStack {
            Button { model.page(-1) } label: { Image(systemName: "chevron.left").font(.title) }
                .disabled(i == 0)
            Spacer()
            Button { model.page(1) } label: { Image(systemName: "chevron.right").font(.title) }
                .disabled(i >= order.count - 1)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white.opacity(0.7))
        .padding(.horizontal, 16)
    }

    @ViewBuilder private func menu(_ variant: LibraryListing.VariantEntry) -> some View {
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
            Text(keeper.name).fontWeight(.semibold)
            if let date = keeper.date { Text(date.formatted(date: .abbreviated, time: .shortened)) }
            if let camera = keeper.camera.map(Self.cameraLine), !camera.isEmpty { Text(camera) }
            Spacer()
            originalStatus
            let order = model.pageOrder
            if let i = order.firstIndex(of: keeper.id) { Text("\(i + 1) of \(order.count)").monospacedDigit() }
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

/// The keeper's variants, oldest first: the one shown is outlined, the main one starred, each
/// with its export dot.
private struct VariantStrip<Menu: View>: View {
    let keeper: LibraryListing.Keeper
    let shown: UUID?
    let select: (UUID) -> Void
    @ViewBuilder let menu: (LibraryListing.VariantEntry) -> Menu

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 10) {
                ForEach(keeper.variants) { variant in
                    VStack(spacing: 4) {
                        PreviewImage(entry: variant, pixels: 240)
                            .frame(width: 96, height: 64)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .overlay {
                                RoundedRectangle(cornerRadius: 5)
                                    .strokeBorder(variant.id == shown ? Color.accentColor : .clear, lineWidth: 2)
                                    .padding(-2)
                            }
                        HStack(spacing: 3) {
                            if variant.isMain { Image(systemName: "star.fill").font(.caption2).help("Main variant") }
                            Text(variant.name).lineLimit(1)
                            switch variant.state {
                            case .exported: Text("✓").help("Exported")
                            case .changedSinceExport: Text("●").foregroundStyle(.orange).help("Changed since export")
                            case .never: EmptyView()
                            }
                        }
                        .font(.caption)
                        .frame(maxWidth: 110)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { select(variant.id) }
                    .contextMenu { menu(variant) }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .scrollIndicators(.never)
    }
}
