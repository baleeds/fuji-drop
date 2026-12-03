import AuthenticationServices
import FujiDropKit
import Photos
import SwiftUI
import UIKit

/// Navigation values for the Library side.
struct LibraryDayRef: Hashable { let id: String }
struct LibraryMomentRef: Hashable { let ids: [String] }

// MARK: - Days

/// The home screen: a collage per day of what you've kept, newest first. While a camera is
/// plugged in, a banner offers to show its card.
struct LibraryDaysFeed: View {
    @ObservedObject var library: LibraryModel
    let model: CullingModel
    let camera: CameraSession
    @Binding var bannerClosedFor: String?
    let connect: () -> Void
    let showCard: () -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        ScrollView {
            if library.access == .limited { limitedNotice }
            LibraryStoreBanner()
            MigrationBanner(model: model, library: library)
            content
        }
        // Its own view: it follows every camera and import change, the feed doesn't need to.
        .safeAreaInset(edge: .top, spacing: 0) {
            CameraBanner(model: model, camera: camera, closedFor: $bannerClosedFor, showCard: showCard)
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private var content: some View {
        if !library.loaded {
            ProgressView().padding(.top, 120)
        } else if library.access == .denied {
            ContentUnavailableView {
                Label("Keepers can't see Photos", systemImage: "photo.badge.exclamationmark")
            } description: {
                Text("Your kept photos are in Photos. Allow access to see them here.")
            } actions: {
                Button("Open Settings") { openURL.settings() }
                    .buttonStyle(.borderedProminent)
            }
            .padding(.top, 80)
        } else if library.days.isEmpty {
            LibraryWelcome(connect: connect)
        } else {
            LazyVStack(spacing: 14) {
                ForEach(library.days) { day in
                    NavigationLink(value: LibraryDayRef(id: day.id)) {
                        DayCollage(title: day.title, subtitle: day.subtitle, samples: day.sampleIDs) { id in
                            KeeperImage(picture: id.flatMap { library.keepers[$0]?.picture })
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 16)
        }
    }

    private var limitedNotice: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Keepers can only see some of your photos, so some keepers may be missing.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Change") { openURL.settings() }
                .font(.footnote.weight(.semibold))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

}

/// Over the Library while a camera is plugged in: "Reading X-T1's card…", then
/// "X-T1 connected" with Show card, until closed for that camera.
private struct CameraBanner: View {
    @ObservedObject var model: CullingModel
    @ObservedObject var camera: CameraSession
    @Binding var closedFor: String?
    let showCard: () -> Void

    var body: some View {
        banner.animation(.default, value: bannerText)
    }

    /// What the banner says, or nil when it's hidden: while the card is read, then once it's ready.
    private var bannerText: String? {
        if model.connection == .connected, model.source == .camera, let id = model.cameraID {
            return closedFor == id ? nil : "\(id) connected"
        }
        if model.connection == .none {
            switch camera.phase {
            case .opening(let name), .loadingCatalog(let name): return "Reading \(name)'s card…"
            default: return nil
            }
        }
        return nil
    }

    @ViewBuilder private var banner: some View {
        if let text = bannerText {
            let ready = model.connection == .connected
            HStack(spacing: 12) {
                Image(systemName: "camera.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(text).font(.subheadline.weight(.semibold))
                    if ready {
                        let count = model.days.reduce(0) { $0 + $1.shotIDs.count }
                        Text(count == 1 ? "1 shot on the card" : "\(count) shots on the card")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if ready {
                    Button("Show Card", action: showCard)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    Button("Close", systemImage: "xmark") { closedFor = model.cameraID }
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

/// An empty Library: what the app does, and Connect.
private struct LibraryWelcome: View {
    let connect: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            KeepersIntro()
            Button(action: connect) {
                Text("Connect Camera").font(.headline).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.top, 32)
            Text("The photos you keep show up here, and stay here once the camera's unplugged.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 12)
        }
        .padding(.horizontal, 24)
        .padding(.top, 48)
    }
}

/// The mark, the name and one line about the app (empty Library and the Connect sheet).
struct KeepersIntro: View {
    var body: some View {
        VStack(spacing: 0) {
            Image("KeepersMark")
                .resizable()
                .scaledToFit()
                .frame(width: 168, height: 168)
                .accessibilityHidden(true)
            Text("Keepers")
                .font(.largeTitle.weight(.bold))
                .padding(.top, 8)
            Text("Bring a day's shots over from your Fujifilm, keep the best of each moment, and save them to Photos.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
        }
    }
}

// MARK: - One day

/// A day's keepers: one full-width photo per moment. Select picks moments (each with all its
/// keepers) to export together.
struct LibraryMomentsFeed: View {
    @ObservedObject var library: LibraryModel
    let dayID: String
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var exporting: ExportRequest?

    var body: some View {
        if let day = library.day(dayID) {
            ScrollView {
                // Edit and export depend on the store: say when it can't be used.
                LibraryStoreBanner(showsWaiting: false)
                LazyVStack(spacing: 3) {
                    ForEach(day.moments, id: \.first) { ids in
                        if selecting {
                            Button { toggle(ids) } label: { tile(ids) }
                                .buttonStyle(.plain)
                                .overlay(alignment: .topLeading) {
                                    let count = ids.filter(selected.contains).count
                                    SelectionCircle(state: count > 0 ? .selected : .unselected, count: count,
                                                    label: count > 0 ? "\(count) selected" : "Select") { toggle(ids) }
                                }
                        } else {
                            NavigationLink(value: LibraryMomentRef(ids: ids)) { tile(ids) }
                                .buttonStyle(.plain)
                        }
                    }
                }
            }
            .navigationTitle(selecting ? selectionTitle : day.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !selectable(day.moments.flatMap { $0 }).isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button(selecting ? "Cancel" : "Select") {
                            selecting.toggle()
                            selected = []
                        }
                    }
                }
                if selecting {
                    // In place of Back while selecting, like Photos.
                    ToolbarItem(placement: .topBarLeading) {
                        let all = day.moments.flatMap { $0 }
                        Button(allSelected(all) ? "Deselect All" : "Select All") { toggle(all) }
                    }
                }
            }
            .navigationBarBackButtonHidden(selecting)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if selecting {
                    SelectionBar(count: selected.count) {
                        exporting = ExportRequest(keys: orderedSelection(day), variant: nil)
                    }
                }
            }
            .exportSheet(item: $exporting) { selecting = false; selected = [] }
        } else {
            ContentUnavailableView("Nothing kept from this day", systemImage: "photo.on.rectangle")
        }
    }

    private func tile(_ ids: [String]) -> some View {
        let hero = library.keepers[ids[0]]
        // An original that needs attention (missing first), as the viewer and strip mark it.
        let status = ids.compactMap { library.keepers[$0]?.originalStatus }.filter(\.needsAttention)
            .min { ($0 == .missing ? 0 : 1) < ($1 == .missing ? 0 : 1) }
        return MomentTile(aspect: hero?.picture.aspect,
                          title: library.timeLabel(ids[0]), count: ids.count,
                          badge: status?.label, badgeSymbol: status?.symbol,
                          edited: hero?.isEdited == true) {
            KeeperImage(picture: hero?.picture)
        }
    }

    private var selectionTitle: String { "Select Keepers" }

    /// Selects these library keepers (a moment, or the whole day), or clears them if all were.
    private func toggle(_ ids: [String]) {
        let keys = selectable(ids)
        if allSelected(ids) { selected.subtract(keys) } else { selected.formUnion(keys) }
    }

    private func allSelected(_ ids: [String]) -> Bool {
        let keys = selectable(ids)
        return !keys.isEmpty && keys.allSatisfy(selected.contains)
    }

    /// The ones that can be exported (in the library).
    private func selectable(_ ids: [String]) -> [String] {
        ids.filter { library.keepers[$0]?.isInLibrary == true }
    }

    private func orderedSelection(_ day: LibraryModel.Day) -> [String] {
        day.moments.flatMap { $0 }.filter(selected.contains)
    }
}

/// Keepers (and, for one, the variant shown) for the export sheet.
struct ExportRequest: Identifiable {
    let id = UUID()
    let keys: [String]
    let variant: UUID?
}

extension View {
    /// The export sheet for a request, from the viewer or a selection.
    /// `onExport`: the export started (select mode ends then, not when the sheet is cancelled).
    func exportSheet(item: Binding<ExportRequest?>, onExport: @escaping () -> Void = {}) -> some View {
        sheet(item: item) { request in
            ExportSheet(keys: request.keys, variant: request.variant, onExport: onExport)
                .presentationDetents([.medium, .large])
        }
    }
}

// MARK: - Viewer

/// A kept photo full screen, opened from its moment: zoomable, swiping through the whole day.
/// The main actions float over the bottom of the photo, within thumb's reach; the keeper's
/// day's keepers, with the shown one's variants, in one strip below it.
struct LibraryViewer: View {
    @ObservedObject var library: LibraryModel
    let ids: [String]
    @State private var current: String?
    @State private var editing: LibraryEditRef?
    @State private var confirmRemove: String?
    @State private var confirmDelete: String?
    @State private var exporting: ExportRequest?
    /// The keeper whose Info is open.
    @State private var showingInfo: LibraryModel.Keeper?
    /// Select mode: keepers picked in the strip, to export together.
    @State private var selecting = false
    @State private var selected: Set<String> = []
    /// The variant shown per keeper, when it isn't the main one.
    @State private var shownVariants: [String: UUID] = [:]
    @State private var renaming: VariantAction?
    @State private var newName = ""
    @State private var confirmDeleteVariant: VariantAction?
    /// Find original: the keeper whose original is being picked in Files.
    @State private var findingOriginal: String?
    /// Edit with no original here: why, and Find original….
    @State private var cantEdit: String?
    @State private var relinkError: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // The whole day, for swiping; the strip shows the shown photo's moment.
        let moments = ([current].compactMap { $0 } + ids).lazy.map(library.liveDayMoments).first { !$0.isEmpty } ?? []
        let day = moments.flatMap { $0 }
        let shown = current.flatMap { day.contains($0) ? $0 : nil } ?? library.liveMoment(ids).first ?? day.first
        VStack(spacing: 0) {
            if let shown, let keeper = library.keepers[shown] {
                let variant = shownVariant(of: keeper)
                LibraryPager(library: library, day: day, shown: shown,
                             current: Binding(get: { shown }, set: { current = $0 }),
                             picture: { page($0)?.picture },
                             findOriginal: { findingOriginal = $0 })
                .overlay(alignment: .top) {
                    LibraryStoreBanner(showsWaiting: false).environment(\.colorScheme, .dark)
                }
                .overlay(alignment: .bottom) {
                    if selecting {
                        SelectionBar(count: selected.count, cancel: { selecting = false; selected = [] }) {
                            exporting = ExportRequest(keys: day.filter(selected.contains), variant: nil)
                        }
                    } else {
                        actionBar(keeper, day: day)
                    }
                }
                if day.count > 1 || keeper.variants.count > 1 { dayStrip(moments, shown: shown, variant: variant?.id) }
            } else {
                Spacer()
            }
        }
        .background(.black)
        .navigationTitle(title(day, shown: shown))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.black, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) { header(day, shown: shown) }
            moreMenu(day, shown: shown)
        }
        .confirmationDialog("Remove from Keepers?", isPresented: removing, titleVisibility: .hidden,
                            presenting: confirmRemove) { id in
            Button("Remove from Keepers", role: .destructive) {
                current = neighbour(of: id, in: day)
                library.remove(id)
            }
        } message: { _ in
            Text("It stays in Photos. Next time its card is plugged in, it shows as not saved.")
        }
        .confirmationDialog("Delete Keeper?", isPresented: deleting, titleVisibility: .hidden,
                            presenting: confirmDelete) { id in
            Button("Delete", role: .destructive) {
                let next = neighbour(of: id, in: day)
                Task {
                    await library.delete(id)
                    if library.keepers[id] == nil { current = next }
                }
            }
        } message: { _ in
            Text("The original and all its variants leave the Keepers Library on every device. Photos you exported stay where they are.")
        }
        .modifier(VariantDialogs(renaming: $renaming, newName: $newName, confirmDelete: $confirmDeleteVariant,
                                 shownVariants: $shownVariants, change: variantChange))
        .modifier(FindOriginal(library: library, findingOriginal: $findingOriginal, cantEdit: $cantEdit))
        .exportSheet(item: $exporting) { selecting = false; selected = [] }
        .alert(library.failure?.title ?? "", isPresented: failureShown, presenting: library.failure) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0.message) }
        .sheet(item: $showingInfo) { keeper in
            KeeperInfoSheet(keeper: keeper, variant: shownVariant(of: keeper)?.id)
                .presentationDetents([.medium, .large])
        }
        .fullScreenCover(item: $editing) { ref in
            EditorView(target: ref.target, name: ref.name) { library.model.camera.record($0) }
        }
        // The day's last photo went: nothing left to show.
        .onChange(of: day.isEmpty) { if day.isEmpty { dismiss() } }
    }

    /// The day over the time, like Photos: "Oct 27, 2026" / "6:58 PM · 2 of 5".
    private func header(_ frames: [String], shown: String?) -> some View {
        PhotoHeader(date: shown.flatMap { library.keepers[$0]?.date }, detail: title(frames, shown: shown))
    }

    /// Less used actions, top right.
    @ToolbarContentBuilder
    private func moreMenu(_ frames: [String], shown: String?) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            if let shown, let keeper = library.keepers[shown] {
                Menu {
                    if keeper.isInLibrary, frames.count > 1 {
                        Button("Select", systemImage: "checkmark.circle") {
                            selecting = true
                            selected = [shown]
                        }
                    }
                    if keeper.originalStatus == .missing {
                        Button("Find Original…", systemImage: "magnifyingglass") { findingOriginal = shown }
                    }
                    if !keeper.isInLibrary {
                        Button("Remove from Keepers", systemImage: "minus.circle") { confirmRemove = shown }
                    }
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
            }
        }
    }

    /// The main actions, floating over the bottom of the photo.
    private func actionBar(_ keeper: LibraryModel.Keeper, day: [String]) -> some View {
        PhotoActionBar {
            if keeper.isInLibrary {
                PhotoBarButton(title: "Export", symbol: "square.and.arrow.up", hint: "To Photos, Files or another app") {
                    exporting = ExportRequest(keys: [keeper.id], variant: shownVariant(of: keeper)?.id)
                }
            }
            PhotoBarButton(title: "Edit", symbol: "slider.horizontal.3", hint: "Edits the photo, with scopes") { edit(keeper) }
            PhotoBarButton(title: "Info", symbol: "info.circle", hint: "Camera details, backup and exports") {
                showingInfo = keeper
            }
            PhotoBarButton(title: "Delete", symbol: "trash",
                           hint: keeper.isInLibrary ? "Deletes it from the Keepers Library on every device" : "Deletes it from Photos") {
                if keeper.isInLibrary {
                    confirmDelete = keeper.id
                } else {
                    // Photos asks to confirm.
                    let next = neighbour(of: keeper.id, in: day)
                    Task {
                        await library.delete(keeper.id)
                        if library.keepers[keeper.id] == nil { current = next }
                    }
                }
            }
        }
    }

    private func edit(_ keeper: LibraryModel.Keeper) {
        if let asset = keeper.asset {
            editing = LibraryEditRef(target: .photos(assetID: asset.localIdentifier), name: keeper.name)
        } else if keeper.originalStatus?.isAvailable == false {
            cantEdit = keeper.id
        } else {
            editing = LibraryEditRef(target: .library(key: keeper.id, variant: shownVariant(of: keeper)?.id),
                                     name: keeper.name)
        }
    }

    private func dayStrip(_ moments: [[String]], shown: String, variant: UUID?) -> some View {
        DayStrip(library: library, moments: moments, current: shown, currentVariant: variant,
                 selected: selecting ? selected : nil,
                 selectFrame: { id in
                     if selecting, library.keepers[id]?.isInLibrary == true { selected.formSymmetricDifference([id]) }
                     current = id
                 },
                 selectVariant: { shownVariants[shown] = $0 },
                 rename: { v in
                     newName = v.name
                     renaming = VariantAction(key: shown, id: v.id, name: v.name)
                 },
                 makeMain: { v in variantChange { try await $0.setMainVariant(v.id, of: shown) } },
                 delete: { v in confirmDeleteVariant = VariantAction(key: shown, id: v.id, name: v.name) })
    }

    /// The variant chosen in the strip if it's still there, else the main one.
    private func shownVariant(of keeper: LibraryModel.Keeper) -> LibraryModel.VariantInfo? {
        keeper.variants.first { $0.id == shownVariants[keeper.id] } ?? keeper.variants.first(where: \.isMain)
    }

    /// Runs a change to the library's variants, then refreshes.
    private func variantChange(_ change: @escaping (KeepersLibrary) async throws -> Void) {
        Task {
            guard let lib = AppLibrary.shared.library else { return }
            do {
                try await change(lib)
            } catch {
                library.report("Couldn't Change the Variant", error)
            }
            AppLibrary.shared.changed()
        }
    }

    private var deleting: Binding<Bool> {
        Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })
    }

    private var failureShown: Binding<Bool> {
        Binding(get: { library.failure != nil }, set: { if !$0 { library.failure = nil } })
    }

    private var removing: Binding<Bool> {
        Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } })
    }

    /// The photo to show once `id` is gone: the next one, else the previous.
    private func neighbour(of id: String, in frames: [String]) -> String? {
        guard let i = frames.firstIndex(of: id) else { return nil }
        return frames.indices.contains(i + 1) ? frames[i + 1] : (i > 0 ? frames[i - 1] : nil)
    }

    /// A neighbour for the pager: its key and the picture it would show (its chosen variant).
    private func page(_ key: String) -> LibraryPage? {
        guard let keeper = library.keepers[key] else { return nil }
        return LibraryPage(key: key, picture: shownVariant(of: keeper).map { .library($0.picture) } ?? keeper.picture)
    }

    private func title(_ frames: [String], shown: String?) -> String {
        guard let shown else { return "" }
        let time = library.timeLabel(shown)
        guard frames.count > 1 else { return time }
        return "\(time) · \((frames.firstIndex(of: shown) ?? 0) + 1) of \(frames.count)"
    }
}

/// Rename and delete for the viewer's variant strip.
private struct VariantDialogs: ViewModifier {
    @Binding var renaming: VariantAction?
    @Binding var newName: String
    @Binding var confirmDelete: VariantAction?
    @Binding var shownVariants: [String: UUID]
    let change: (@escaping (KeepersLibrary) async throws -> Void) -> Void

    func body(content: Content) -> some View {
        content
            .alert("Rename Variant", isPresented: isRenaming, presenting: renaming) { action in
                TextField("Name", text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Rename") {
                    let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty, name != action.name else { return }
                    change { try await $0.updateVariant(action.id, of: action.key, name: name) }
                }
            }
            .confirmationDialog("Delete Variant?", isPresented: deleting, titleVisibility: .hidden,
                                presenting: confirmDelete) { action in
                Button("Delete “\(action.name)”", role: .destructive) {
                    if shownVariants[action.key] == action.id { shownVariants[action.key] = nil }
                    change { try await $0.deleteVariant(action.id, of: action.key) }
                }
            } message: { _ in
                Text("This variant is deleted on every device. Photos you exported stay where they are.")
            }
    }

    private var isRenaming: Binding<Bool> {
        Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
    }

    private var deleting: Binding<Bool> {
        Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })
    }
}

/// Find original… (Files, then relink) and the note when Edit has no original to work on.
private struct FindOriginal: ViewModifier {
    let library: LibraryModel
    @Binding var findingOriginal: String?
    @Binding var cantEdit: String?
    @State private var picking = false
    @State private var failure: String?

    func body(content: Content) -> some View {
        content
            .alert(cantEditTitle, isPresented: cantEditShown, presenting: cantEdit) { key in
                if library.keepers[key]?.originalStatus == .missing {
                    Button("Find Original…") { findingOriginal = key }
                }
                Button("OK", role: .cancel) {}
            } message: { key in
                Text(library.keepers[key]?.originalStatus == .missing
                     ? "Keepers edits from the original, and it isn't in the library. Find it in Files to edit again; exports meanwhile are preview size."
                     : "The original is still uploading from another device. You can edit once it arrives.")
            }
            .onChange(of: findingOriginal) { if findingOriginal != nil { picking = true } }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.rawImage, .image, .data]) { result in
                guard let key = findingOriginal else { return }
                findingOriginal = nil
                guard case .success(let url) = result else { return }
                Task {
                    do {
                        try await AppLibrary.shared.relinkOriginal(of: key, from: url)
                        Haptics.success()
                    } catch {
                        failure = error.localizedDescription
                    }
                }
            }
            .onChange(of: picking) { if !picking, findingOriginal != nil { findingOriginal = nil } }
            .alert("Couldn't use that file", isPresented: failureShown, presenting: failure) { _ in
                Button("OK", role: .cancel) {}
            } message: { Text($0) }
    }

    private var cantEditTitle: String {
        library.keepers[cantEdit ?? ""]?.originalStatus == .missing ? "Original Missing" : "Original Not Here Yet"
    }

    private var cantEditShown: Binding<Bool> {
        Binding(get: { cantEdit != nil }, set: { if !$0 { cantEdit = nil } })
    }

    private var failureShown: Binding<Bool> {
        Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
    }
}

/// A variant to rename or delete.
private struct VariantAction {
    let key: String
    let id: UUID
    let name: String
}

/// A photo's main actions in a glass bar floating over its bottom edge, within thumb's reach
/// (the Library viewer and the import viewer).
struct PhotoActionBar<Content: View>: View {
    /// How much of the photo's bottom the bar covers, for marks that must stay clear of it.
    static var height: CGFloat { 76 }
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

/// Select mode's bar, in place of the actions: how many are picked, Export, and (in the
/// viewer) Cancel.
struct SelectionBar: View {
    let count: Int
    var cancel: (() -> Void)?
    let export: () -> Void

    var body: some View {
        PhotoActionBar {
            if let cancel {
                PhotoBarButton(title: "Cancel", symbol: "xmark", action: cancel)
            }
            Text(count == 0 ? "None Selected" : "\(count) Selected")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
            PhotoBarButton(title: "Export", symbol: "square.and.arrow.up", action: export)
                .disabled(count == 0)
                .opacity(count == 0 ? 0.4 : 1)
        }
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

/// The day's keepers in one strip, moment by moment (a little gap between moments), so a day
/// of one-photo moments browses like a film strip. The photo on screen opens into its variants
/// when it has several: tap one to show it, long-press to rename, make main or delete. Other
/// frames with variants carry a stack badge.
private struct DayStrip: View {
    @ObservedObject var library: LibraryModel
    let moments: [[String]]
    let current: String
    let currentVariant: UUID?
    /// Select mode's picks; nil when not selecting.
    let selected: Set<String>?
    let selectFrame: (String) -> Void
    let selectVariant: (UUID) -> Void
    let rename: (LibraryModel.VariantInfo) -> Void
    let makeMain: (LibraryModel.VariantInfo) -> Void
    let delete: (LibraryModel.VariantInfo) -> Void

    /// Tall enough for an opened variant group (thumbnail, name, padding) with a margin.
    static var height: CGFloat { 96 }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .center, spacing: 12) {
                    ForEach(moments, id: \.first) { moment in
                        HStack(alignment: .center, spacing: 3) {
                            ForEach(moment, id: \.self) { id in
                                let variants = library.keepers[id]?.variants ?? []
                                Group {
                                    if id == current, variants.count > 1 {
                                        variantGroup(variants)
                                    } else {
                                        frame(id, variants: variants.count)
                                    }
                                }
                                .id(id)
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
            }
            // One height whether or not the photo shown opens into its variants, so the photo
            // above doesn't resize as you page past one that does.
            .frame(height: Self.height)
            .onAppear { proxy.scrollTo(current, anchor: .center) }
            .onChange(of: current) { withAnimation { proxy.scrollTo(current, anchor: .center) } }
        }
        .background(.black)
        .environment(\.colorScheme, .dark)
        .animation(.snappy(duration: 0.25), value: current)
    }

    private func frame(_ id: String, variants: Int) -> some View {
        let keeper = library.keepers[id]
        return KeeperImage(picture: keeper?.picture)
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay {
                if id == current { RoundedRectangle(cornerRadius: 6).strokeBorder(.white, lineWidth: 2.5) }
            }
            .overlay(alignment: .topTrailing) {
                if keeper?.isEdited == true { EditedMark().padding(3) }
            }
            .overlay(alignment: .bottomTrailing) {
                if variants > 1 {
                    Label("\(variants)", systemImage: "square.stack.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 3).padding(.vertical, 1)
                        .background(.black.opacity(0.6), in: Capsule())
                        .padding(3)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let status = keeper?.originalStatus, status.needsAttention {
                    Image(systemName: status.symbol)
                        .font(.caption2).foregroundStyle(status == .missing ? .yellow : .white)
                        .shadow(color: .black.opacity(0.6), radius: 2)
                        .padding(3)
                }
            }
            .overlay(alignment: .topLeading) {
                if let selected {
                    Image(systemName: selected.contains(id) ? "checkmark.circle.fill" : "circle")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white, .blue)
                        .shadow(radius: 2)
                        .padding(3)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { selectFrame(id) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(frameLabel(id, variants: variants))
            .accessibilityAddTraits(id == current ? [.isButton, .isSelected] : .isButton)
    }

    private func variantGroup(_ variants: [LibraryModel.VariantInfo]) -> some View {
        HStack(alignment: .top, spacing: 6) {
            ForEach(variants) { v in
                VStack(spacing: 3) {
                    KeeperImage(picture: .library(v.picture))
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay {
                            if v.id == currentVariant {
                                RoundedRectangle(cornerRadius: 6).strokeBorder(.white, lineWidth: 2.5)
                            }
                        }
                    HStack(spacing: 2) {
                        if v.isMain { Image(systemName: "star.fill").font(.system(size: 7)) }
                        Text(v.name).lineLimit(1)
                        ExportDot(state: v.state)
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(v.id == currentVariant ? .white : .secondary)
                    .frame(maxWidth: 60)
                }
                .contentShape(Rectangle())
                .onTapGesture { selectVariant(v.id) }
                .contextMenu {
                    Button("Rename…", systemImage: "pencil") { rename(v) }
                    if !v.isMain { Button("Make Main", systemImage: "star") { makeMain(v) } }
                    Button("Delete", systemImage: "trash", role: .destructive) { delete(v) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityAction(named: "Rename") { rename(v) }
                .accessibilityAction(named: "Make Main") { if !v.isMain { makeMain(v) } }
                .accessibilityAction(named: "Delete") { delete(v) }
                .accessibilityLabel(variantLabel(v))
                .accessibilityAddTraits(v.id == currentVariant ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(4)
        .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    private func frameLabel(_ id: String, variants: Int) -> String {
        var parts = [library.timeLabel(id)]
        if variants > 1 { parts.append("\(variants) variants") }
        if library.keepers[id]?.isEdited == true { parts.append("edited") }
        if let status = library.keepers[id]?.originalStatus, status.needsAttention { parts.append(status.label) }
        if selected?.contains(id) == true { parts.append("selected") }
        return parts.joined(separator: ", ")
    }

    private func variantLabel(_ v: LibraryModel.VariantInfo) -> String {
        var parts = ["Variant \(v.name)"]
        if v.isMain { parts.append("main") }
        switch v.state {
        case .exported: parts.append("exported")
        case .changedSinceExport: parts.append("changed since export")
        case .never: break
        }
        return parts.joined(separator: ", ")
    }
}

/// ✓ exported (from any device), ● changed since its last export; nothing if never exported.
struct ExportDot: View {
    let state: ExportState

    var body: some View {
        switch state {
        case .exported:
            Image(systemName: "checkmark").font(.system(size: 8, weight: .heavy)).foregroundStyle(.green)
        case .changedSinceExport:
            Circle().fill(.orange).frame(width: 6, height: 6)
        case .never:
            EmptyView()
        }
    }
}

private struct LibraryEditRef: Identifiable {
    let target: EditTarget
    let name: String
    var id: EditTarget { target }
}

/// A keeper's page: its key and the picture it shows (its chosen variant).
struct LibraryPage {
    let key: String
    let picture: KeeperPicture
}

/// The day's keepers in a `PhotoPager`, each with its status marks (original, Edited,
/// export state) on the photo.
private struct LibraryPager: View {
    @ObservedObject var library: LibraryModel
    let day: [String]
    let shown: String
    @Binding var current: String
    let picture: (String) -> KeeperPicture?
    let findOriginal: (String) -> Void

    var body: some View {
        PhotoPager(pages: day, current: $current,
                   version: { AnyHashable(picture($0)?.versionKey ?? "") },
                   load: { key, pixels, priority, deliver in
                       switch picture(key) {
                       case .photos(let asset)?:
                           // PhotoKit fetches ahead and cancels on its own; only the page shown asks.
                           guard priority == .visible else { return }
                           // Zooming in on a Photos asset wants more than the screen.
                           await AssetImageLoader.load(asset, pixels: CGFloat(max(pixels, 4096)), contentMode: .aspectFit) {
                               deliver($0)
                           }
                       case .library(let preview)?:
                           // The preview is ~1920 px; full resolution comes with the editor.
                           if let image = await LibraryImageLoader.load(preview, pixels: pixels, priority: priority) {
                               deliver(image)
                           }
                       case nil:
                           break
                       }
                   },
                   overlay: { key, _, _ in
                       if let keeper = library.keepers[key] {
                           KeeperMarks(keeper: keeper, picture: picture(key), findOriginal: { findOriginal(key) })
                       }
                   })
    }
}

/// A keeper's marks on its photo: the original when it needs attention, Edited, and (with
/// one variant) Changed since export.
private struct KeeperMarks: View {
    let keeper: LibraryModel.Keeper
    let picture: KeeperPicture?
    let findOriginal: () -> Void

    private var variant: LibraryModel.VariantInfo? {
        guard case .library(let p)? = picture else { return nil }
        return keeper.variants.first { $0.id == p.variant }
    }
    private var isEdited: Bool { variant?.isEdited ?? keeper.isEdited }
    /// Edited since its last export (one variant; with several, the strip has their dots). A
    /// photo exported and unchanged needs no mark.
    private var changedSinceExport: Bool {
        keeper.variants.count == 1 && variant?.state == .changedSinceExport
    }

    /// The original, only when something's worth knowing (`needsAttention`).
    private var originalLine: (text: String, symbol: String)? {
        guard let status = keeper.originalStatus, status.needsAttention else { return nil }
        return (status.label, status.symbol)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let original = originalLine {
                HStack(spacing: 8) {
                    Label(original.text, systemImage: original.symbol)
                    if keeper.originalStatus == .missing {
                        Button("Find Original…", action: findOriginal).fontWeight(.bold)
                    }
                }
                .font(.caption.weight(.semibold))
                .infoCapsule()
            }
            if isEdited || changedSinceExport {
                HStack(spacing: 8) {
                    if isEdited { Label("Edited", systemImage: "slider.horizontal.3") }
                    if changedSinceExport {
                        // The orange dot the strip shows for the same state.
                        Label { Text("Changed since export") } icon: { Image(systemName: "circle.fill").foregroundStyle(.orange) }
                    }
                }
                .font(.caption.weight(.semibold))
                .infoCapsule()
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Images

/// A kept photo filling its frame (cropped), from Photos with any edit (a soft version first,
/// then a sharp one sized for the frame) or from the library's preview.
struct KeeperImage: View {
    let picture: KeeperPicture?
    @Environment(\.displayScale) private var displayScale
    /// The image and which photo (and edit) it is, so a reused view never shows another photo.
    @State private var loaded: (key: String, image: UIImage)?

    private var key: String? {
        picture?.versionKey
    }

    var body: some View {
        GeometryReader { geo in
            let pixels = PreviewImageLoader.bucket(Int(max(geo.size.width, geo.size.height) * displayScale))
            ZStack {
                Rectangle().fill(Color.tilePlaceholder)
                if let image = loaded?.key == key ? loaded?.image : nil {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }
            }
            .task(id: "\(key ?? "")@\(pixels)") {
                guard let picture, let key else { return }
                switch picture {
                case .photos(let asset):
                    await AssetImageLoader.load(asset, pixels: CGFloat(pixels)) { loaded = (key, $0) }
                case .library(let library):
                    if let image = await LibraryImageLoader.load(library, pixels: pixels) { loaded = (key, image) }
                }
            }
        }
    }
}

/// "Move your keepers into the library": shown while the Keepers library is on and keepers
/// saved to Photos haven't been moved yet; runs the migration with progress and Pause.
private struct MigrationBanner: View {
    let model: CullingModel
    @ObservedObject var library: LibraryModel
    @ObservedObject private var migration = LibraryMigration.shared
    @ObservedObject private var appLibrary = AppLibrary.shared

    var body: some View {
        let left = appLibrary.isEnabled && appLibrary.library != nil ? migration.pending(model).count : 0
        if migration.running || left > 0 || migration.summary != nil {
            VStack(alignment: .leading, spacing: 8) {
                if migration.running {
                    Text("Moving keepers from Photos · \(migration.done) of \(migration.total)")
                        .font(.subheadline.weight(.semibold))
                    ProgressView(value: Double(migration.done), total: Double(max(migration.total, 1)))
                    HStack {
                        Text(migration.current.map { "Now: \($0)" } ?? "").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Pause") { migration.stop() }.font(.caption.weight(.semibold))
                    }
                } else if left > 0 {
                    Text(left == 1 ? "1 keeper is still in Photos" : "\(left) keepers are still in Photos")
                        .font(.subheadline.weight(.semibold))
                    Text("Move them into the Keepers Library, edits included. Photos isn't changed.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let summary = migration.summary { Text(summary).font(.caption).foregroundStyle(.secondary) }
                    Button(migration.summary == nil ? "Move into Library" : "Resume") { migration.start(model) }
                        .buttonStyle(.borderedProminent)
                } else if let summary = migration.summary {
                    Text("Moved into the Keepers Library").font(.subheadline.weight(.semibold))
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                }
                if !migration.failures.isEmpty, !migration.running {
                    Text(migration.failures.prefix(3).joined(separator: "\n")).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 8)
            .padding(.top, 8)
        }
    }
}

/// The library's one banner when its store can't be used (docs/KEEPERS-LIBRARY-PLAN.md,
/// "Library and viewer"): signed out of Google (Sign in again), full (Manage storage), or
/// unreachable (Try again). Otherwise, while originals wait to upload, a quiet line says so.
struct LibraryStoreBanner: View {
    /// Also the quiet "originals waiting to upload" line (the Days feed; elsewhere only problems).
    var showsWaiting = true
    @ObservedObject private var appLibrary = AppLibrary.shared
    @Environment(\.webAuthenticationSession) private var webAuth
    @Environment(\.openURL) private var openURL
    @State private var working = false

    var body: some View {
        if appLibrary.isEnabled, let problem = appLibrary.storeProblem {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol(problem)).font(.title3).foregroundStyle(.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title(problem)).font(.subheadline.weight(.semibold))
                    Text(detail(problem)).font(.caption).foregroundStyle(.secondary)
                    action(problem)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(working)
                        .padding(.top, 4)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 8)
            .padding(.top, 8)
        } else if showsWaiting, appLibrary.isEnabled, appLibrary.originalsWaiting > 0 {
            Label(appLibrary.originalsWaiting == 1 ? "1 original waiting to upload"
                  : "\(appLibrary.originalsWaiting) originals waiting to upload", systemImage: "arrow.up.circle")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 8)
        }
    }

    private func symbol(_ problem: AppLibrary.StoreProblem) -> String {
        switch problem {
        case .signedOut: return "person.crop.circle.badge.exclamationmark"
        case .full: return "externaldrive.badge.exclamationmark"
        case .unavailable: return "wifi.exclamationmark"
        }
    }

    private func title(_ problem: AppLibrary.StoreProblem) -> String {
        switch problem {
        case .signedOut: return "Signed out of Google Drive"
        case .full:
            let n = appLibrary.originalsWaiting
            return n > 0 ? "Google Drive is full · \(n == 1 ? "1 original" : "\(n) originals") waiting" : "Google Drive is full"
        case .unavailable: return "Can't reach the Keepers Library"
        }
    }

    private func detail(_ problem: AppLibrary.StoreProblem) -> String {
        switch problem {
        case .signedOut: return "Your keepers are safe here. Sign in again to sync and upload originals."
        case .full: return "New originals stay on this iPhone until there's room."
        case .unavailable(let reason): return reason
        }
    }

    @ViewBuilder private func action(_ problem: AppLibrary.StoreProblem) -> some View {
        switch problem {
        case .signedOut:
            Button("Sign In Again") {
                working = true
                Task {
                    await appLibrary.signInWithGoogle { url, scheme in
                        try await webAuth.authenticate(using: url, callbackURLScheme: scheme)
                    }
                    working = false
                }
            }
        case .full:
            Button("Manage Storage") { openURL(URL(string: "https://one.google.com/storage")!) }
        case .unavailable:
            Button("Try Again") {
                working = true
                Task {
                    await appLibrary.sync()
                    working = false
                }
            }
        }
    }
}
