import AuthenticationServices
import FujiDropKit
import Photos
import SwiftUI
import UIKit

/// Navigation values for the Library side.
struct LibraryDayRef: Hashable, Codable { let id: String }
/// The gallery, on the keeper `key`.
struct LibraryPhotoRef: Hashable, Codable { let key: String }
/// The Library's screens over its days, as its navigation path: saved going to the background
/// and put back at launch (iOS closes apps in the background freely).
enum LibraryRoute: Hashable, Codable {
    case day(LibraryDayRef)
    case photo(LibraryPhotoRef)

    // Coded as Swift codes such an enum (`{"day": {"_0": …}}`), and reading the place the
    // version with moments saved: its viewer (`moment`, opened on `start` or its first) is
    // the gallery on that photo.
    private enum CodingKeys: String, CodingKey { case day, photo, moment }
    private enum Payload: String, CodingKey { case value = "_0" }
    private struct OldMoment: Decodable {
        let ids: [String]
        let start: String?
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let day = try? c.nestedContainer(keyedBy: Payload.self, forKey: .day) {
            self = .day(try day.decode(LibraryDayRef.self, forKey: .value))
        } else if let photo = try? c.nestedContainer(keyedBy: Payload.self, forKey: .photo) {
            self = .photo(try photo.decode(LibraryPhotoRef.self, forKey: .value))
        } else {
            let old = try c.nestedContainer(keyedBy: Payload.self, forKey: .moment).decode(OldMoment.self, forKey: .value)
            guard let key = old.start ?? old.ids.first else {
                throw DecodingError.dataCorruptedError(forKey: .moment, in: c, debugDescription: "A moment with no photo")
            }
            self = .photo(LibraryPhotoRef(key: key))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .day(let ref):
            var n = c.nestedContainer(keyedBy: Payload.self, forKey: .day)
            try n.encode(ref, forKey: .value)
        case .photo(let ref):
            var n = c.nestedContainer(keyedBy: Payload.self, forKey: .photo)
            try n.encode(ref, forKey: .value)
        }
    }
}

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
    @ObservedObject private var appLibrary = AppLibrary.shared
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
        // Back at the days: opening a day again starts at its top, not at the photo last viewed.
        .onAppear { library.lastViewed = nil }
    }

    @ViewBuilder private var content: some View {
        if library.days.isEmpty, !library.loaded || library.reloading, !appLibrary.firstSyncPending {
            // Opening: usually a moment. Calm, with a spinner only if it takes a while.
            DelayedProgress().padding(.top, 120)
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
        } else if library.days.isEmpty, appLibrary.firstSyncPending {
            // Nothing here yet, but the first sync is still bringing the library down.
            VStack(spacing: 12) {
                ProgressView()
                Text("Getting your library from \(appLibrary.storeKind.title)…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 120)
        } else if library.days.isEmpty {
            LibraryWelcome(connect: connect)
        } else {
            LazyVStack(spacing: 14) {
                ForEach(library.days) { day in
                    NavigationLink(value: LibraryRoute.day(LibraryDayRef(id: day.id))) {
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
            .bannerCard()
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

/// A spinner that shows only after `delay`, so a quick load shows nothing at all.
struct DelayedProgress: View {
    var delay: Duration = .seconds(1)
    @State private var shown = false

    var body: some View {
        ProgressView()
            .opacity(shown ? 1 : 0)
            .animation(.easeIn(duration: 0.3), value: shown)
            .frame(maxWidth: .infinity)
            .task {
                try? await Task.sleep(for: delay)
                shown = true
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
            Text("Bring a day's shots over from your camera, keep the best of each moment, and edit them in your Keepers Library.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
        }
    }
}

// MARK: - One day

/// A day's keepers: a grid of square tiles in time order, as Photos shows them. A tap opens the
/// gallery on the photo; in Select mode it picks it (the selection the gallery shares).
struct LibraryDayGrid: View {
    @ObservedObject var library: LibraryModel
    @ObservedObject private var mode: LibrarySelectMode
    let dayID: String

    init(library: LibraryModel, dayID: String) {
        self.library = library
        mode = library.selection
        self.dayID = dayID
    }

    private static let spacing: CGFloat = 2

    var body: some View {
        if let day = library.day(dayID) {
            let selecting = mode.selecting
            GeometryReader { geo in
                // Three across in portrait, more as the screen widens.
                let columns = max(3, Int(geo.size.width / 130))
                ScrollView {
                    ScrollViewReader { proxy in
                        // Edit and export depend on the store: say when it can't be used.
                        LibraryStoreBanner(showsWaiting: false)
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Self.spacing), count: columns),
                                  spacing: Self.spacing) {
                            ForEach(day.keepers, id: \.self) { id in
                                cell(id, selecting: selecting)
                            }
                        }
                        // Back from the gallery: the photo last shown, which swiping may have
                        // taken far from the one opened.
                        .onAppear {
                            if let last = library.lastViewed, day.keepers.contains(last) {
                                proxy.scrollTo(last, anchor: .center)
                            }
                        }
                    }
                }
            }
            .navigationTitle(selecting ? "Select Keepers" : day.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if day.keepers.contains(where: { library.keepers[$0]?.isInLibrary == true }) {
                    ToolbarItem(placement: .primaryAction) {
                        Button(selecting ? "Cancel" : "Select") {
                            if selecting { mode.stop() } else { mode.start(in: dayID, keys: library.selectableKeepers(in: dayID)) }
                        }
                    }
                }
                if selecting {
                    // In place of Back while selecting, like Photos.
                    ToolbarItem(placement: .topBarLeading) {
                        Button(mode.picked.allSelected ? "Deselect All" : "Select All") { mode.toggleAll() }
                    }
                }
            }
            .navigationBarBackButtonHidden(selecting)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if selecting { SelectionBar(actions: library.actions) }
            }
        } else {
            ContentUnavailableView("Nothing kept from this day", systemImage: "photo.on.rectangle")
        }
    }

    @ViewBuilder private func cell(_ id: String, selecting: Bool) -> some View {
        let selectable = mode.picked.contains(id)
        let tile = KeeperTile(keeper: library.keepers[id], label: library.timeLabel(id),
                              selected: selecting && mode.picked.selected.contains(id), selecting: selecting && selectable)
            .equatable()
            .id(id)
        Group {
            if selecting, selectable {
                Button { mode.toggle(id) } label: { tile }
                    .buttonStyle(.plain)
            } else if selecting {
                // Can't be picked (still in Photos): dimmed, and it doesn't open the gallery
                // mid-selection.
                tile.opacity(0.4).accessibilityHint("Can't be selected: it's in Photos")
            } else {
                NavigationLink(value: LibraryRoute.photo(LibraryPhotoRef(key: id))) { tile }
                    .buttonStyle(.plain)
            }
        }
        // The one menu: on the selection when it's in it, else on this photo.
        .contextMenu { PhoneActionsMenu(actions: library.actions, clicked: id) }
    }
}

/// A keeper in the day grid: its picture cropped square, its marks (`keeperMarks`), and the
/// select circle in Select mode. Compared as plain values (`.equatable()`), so a tap redraws
/// only the tiles whose selection changed.
private struct KeeperTile: View, Equatable {
    let keeper: LibraryModel.Keeper?
    let label: String
    let selected: Bool
    /// Select mode, and this one can be picked.
    let selecting: Bool

    static func == (a: Self, b: Self) -> Bool {
        a.label == b.label && a.selected == b.selected && a.selecting == b.selecting
            && a.keeper?.picture.versionKey == b.keeper?.picture.versionKey && a.keeper?.isEdited == b.keeper?.isEdited
            && a.keeper?.variants.count == b.keeper?.variants.count && a.keeper?.originalStatus == b.keeper?.originalStatus
    }

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay { KeeperImage(picture: keeper?.picture) }
            .clipped()
            .keeperMarks(keeper, variants: keeper?.variants.count ?? 0)
            .overlay {
                if selected { Rectangle().fill(.white.opacity(0.2)) }
            }
            .overlay(alignment: .bottomTrailing) {
                if selecting { SelectCheck(selected: selected, size: 22).padding(5) }
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityLabel(label)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension View {
    /// A keeper's marks on a thumbnail, the same in the day grid and the strip: Edited, a stack
    /// with the count when it has `variants` (more than one), and the original when it needs
    /// attention.
    func keeperMarks(_ keeper: LibraryModel.Keeper?, variants: Int) -> some View {
        self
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
    }
}

/// Keepers (and, for one, the variant shown) for the export sheet.
struct ExportRequest: Identifiable {
    let id = UUID()
    let keys: [String]
    let variant: UUID?
}


// MARK: - Viewer

/// The gallery: a kept photo full screen, zoomable, swiping through its whole day. The main
/// actions float over the bottom of the photo, within thumb's reach; the day's keepers, with the
/// shown one's variants, in one strip below it. Select mode is the day grid's (one selection).
struct LibraryViewer: View {
    @ObservedObject var library: LibraryModel
    @ObservedObject private var mode: LibrarySelectMode
    /// The day it opened in: it swipes through that day only. State, so it outlasts the keeper
    /// it opened on (deleted).
    @State private var dayID: String?
    @State private var current: String
    /// The variant shown per keeper, when it isn't the main one: the Library's copy to begin
    /// with, and given back as it changes, so it outlasts this viewer.
    @State private var shownVariants: [String: UUID]
    @Environment(\.dismiss) private var dismiss
    private var actions: PhoneLibraryActions { library.actions }

    /// `start`: the keeper to open on.
    init(library: LibraryModel, start: String) {
        _library = ObservedObject(wrappedValue: library)
        mode = library.selection
        _dayID = State(initialValue: library.dayID(of: start))
        _current = State(initialValue: start)
        _shownVariants = State(initialValue: library.shownVariants)
    }

    private var selecting: Bool { mode.selecting }

    var body: some View {
        // The whole day, for swiping and for the strip: the day it opened in, else (not in the
        // Library when it opened, or its day changed in a reload) the shown photo's day now.
        let liveDayID = dayID.flatMap { library.day($0) == nil ? nil : $0 } ?? library.dayID(of: current)
        let day = liveDayID.flatMap { library.day($0)?.keepers } ?? []
        let shown = day.contains(current) ? current : day.first
        VStack(spacing: 0) {
            if let shown, let keeper = library.keepers[shown] {
                let variant = shownVariant(of: keeper)
                LibraryPager(library: library, day: day, shown: shown,
                             current: Binding(get: { shown }, set: { current = $0 }),
                             picture: { page($0)?.picture },
                             findOriginal: { actions.findingOriginal = $0 })
                // Above the photo, not over it: the photo's own marks sit at its top.
                .safeAreaInset(edge: .top, spacing: 0) {
                    LibraryStoreBanner(showsWaiting: false).environment(\.colorScheme, .dark)
                }
                .overlay(alignment: .bottom) {
                    if selecting { SelectionBar(actions: actions) } else { actionBar(keeper, shown: shownRef(keeper)) }
                }
                if day.count > 1 || keeper.variants.count > 1 { dayStrip(day, shown: shown, variant: variant?.id) }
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
            if selecting {
                // As the day grid, but Back stays: the grid keeps the same picks.
                ToolbarItemGroup(placement: .primaryAction) {
                    Button(mode.picked.allSelected ? "Deselect All" : "Select All") { mode.toggleAll() }
                    Button("Cancel") { mode.stop() }
                }
            } else {
                moreMenu(shown: shown)
            }
        }
        // The photo shown went (deleted, removed, or a sync): the next one in the day, else the
        // one before.
        .onChange(of: day) { old, new in
            if !new.contains(current), let next = Self.survivor(of: current, in: old, still: Set(new)) { current = next }
        }
        // Where Back to the day scrolls to, and the photo the viewer's saved on.
        .onChange(of: shown, initial: true) { library.lastViewed = shown }
        .onChange(of: liveDayID) { if let liveDayID { dayID = liveDayID } }
        .onChange(of: shownVariants) { library.shownVariants = shownVariants }
        // The day's last photo went: nothing left to show.
        .onChange(of: day.isEmpty) { if day.isEmpty { dismiss() } }
    }

    /// The day over the time, like Photos: "Oct 27, 2026" / "6:58 PM · 2 of 5".
    private func header(_ frames: [String], shown: String?) -> some View {
        PhotoHeader(date: shown.flatMap { library.keepers[$0]?.date }, detail: title(frames, shown: shown))
    }

    /// Less used actions, top right.
    @ToolbarContentBuilder
    private func moreMenu(shown: String?) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            if let shown, let keeper = library.keepers[shown] {
                Menu {
                    if keeper.isInLibrary, let dayID {
                        Button("Select", systemImage: "checkmark.circle") {
                            mode.start(in: dayID, keys: library.selectableKeepers(in: dayID), with: shown)
                        }
                        Divider()
                    }
                    PhoneActionsMenu(actions: actions, keys: [shown], shown: shownRef(keeper))
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
            }
        }
    }

    /// The main actions, floating over the bottom of the photo: the menu's Export, Edit and
    /// Delete (`PhoneLibraryActions`), with Info.
    private func actionBar(_ keeper: LibraryModel.Keeper, shown: VariantRef?) -> some View {
        PhotoActionBar {
            if keeper.isInLibrary {
                PhotoBarButton(title: "Export", symbol: "square.and.arrow.up", hint: "To Photos, Files or another app") {
                    actions.perform(.export, [keeper.id], shown: shown)
                }
            }
            PhotoBarButton(title: "Edit", symbol: "slider.horizontal.3", hint: "Edits the photo, with scopes") {
                actions.perform(.edit, [keeper.id], shown: shown)
            }
            PhotoBarButton(title: "Info", symbol: "info.circle", hint: "Camera details, backup and exports") {
                actions.info = (keeper, shown?.id)
            }
            PhotoBarButton(title: "Delete", symbol: "trash",
                           hint: keeper.isInLibrary ? "Deletes it from the Keepers Library on every device" : "Deletes it from Photos") {
                actions.perform(.deleteKeepers, [keeper.id])
            }
        }
    }

    private func dayStrip(_ day: [String], shown: String, variant: UUID?) -> some View {
        DayStrip(library: library, keepers: day, current: shown, currentVariant: variant,
                 selected: selecting ? mode.picked.selected : nil,
                 selectFrame: { id in
                     if selecting { mode.toggle(id) }
                     current = id
                 },
                 selectVariant: { shownVariants[shown] = $0 })
    }

    /// The variant shown of `keeper`, as a ref (library keepers).
    private func shownRef(_ keeper: LibraryModel.Keeper) -> VariantRef? {
        shownVariant(of: keeper).map { VariantRef(key: keeper.id, id: $0.id) }
    }

    /// The variant chosen in the strip if it's still there, else the main one.
    private func shownVariant(of keeper: LibraryModel.Keeper) -> LibraryModel.VariantInfo? {
        keeper.variants.first { $0.id == shownVariants[keeper.id] } ?? keeper.variants.first(where: \.isMain)
    }

    /// The photo to show once `id` has gone from `frames`: the nearest of those `still` there,
    /// after it first.
    static func survivor(of id: String, in frames: [String], still: Set<String>) -> String? {
        guard let i = frames.firstIndex(of: id) else { return nil }
        return frames[(i + 1)...].first(where: still.contains) ?? frames[..<i].last(where: still.contains)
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

/// Find original… (Files, then relink) and the note when Edit has no original to work on.
struct FindOriginal: ViewModifier {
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

/// The day's keepers in one strip, in time order. The photo on screen opens into its variants
/// when it has several: tap one to show it, long-press to rename, make main or delete. Other
/// frames with variants carry a stack badge.
private struct DayStrip: View {
    @ObservedObject var library: LibraryModel
    let keepers: [String]
    let current: String
    let currentVariant: UUID?
    /// Select mode's picks; nil when not selecting.
    let selected: Set<String>?
    let selectFrame: (String) -> Void
    let selectVariant: (UUID) -> Void
    private var actions: PhoneLibraryActions { library.actions }

    /// Tall enough for an opened variant group (thumbnail, name, padding) with a margin.
    static var height: CGFloat { 104 }

    var body: some View {
        // One height whether or not the photo shown opens into its variants, so the photo
        // above doesn't resize as you page past one that does.
        ThumbnailStrip(ids: keepers, current: current, height: Self.height) { id in
            let variants = library.keepers[id]?.variants ?? []
            if id == current, variants.count > 1 {
                variantGroup(variants)
            } else {
                frame(id, variants: variants.count)
            }
        }
        .environment(\.colorScheme, .dark)
        .animation(.snappy(duration: 0.25), value: current)
    }

    private func frame(_ id: String, variants: Int) -> some View {
        let keeper = library.keepers[id]
        return KeeperImage(picture: keeper?.picture)
            .frame(width: 64, height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay {
                if id == current { RoundedRectangle(cornerRadius: 6).strokeBorder(.white, lineWidth: 2.5) }
            }
            .keeperMarks(keeper, variants: variants)
            .overlay(alignment: .topLeading) {
                if let selected, keeper?.isInLibrary == true {
                    SelectCheck(selected: selected.contains(id), size: 20).padding(3)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { selectFrame(id) }
            // The one menu: on the selection when it's in it, else on this photo.
            .contextMenu { PhoneActionsMenu(actions: actions, clicked: id) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(frameLabel(id, variants: variants))
            .accessibilityAddTraits(id == current ? [.isButton, .isSelected] : .isButton)
    }

    private func variantGroup(_ variants: [LibraryModel.VariantInfo]) -> some View {
        HStack(alignment: .top, spacing: 6) {
            ForEach(variants) { v in
                VStack(spacing: 3) {
                    KeeperImage(picture: .library(v.picture))
                        .frame(width: 64, height: 64)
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
                // The one menu, on this variant.
                .contextMenu { PhoneActionsMenu(actions: actions, keys: [current], shown: VariantRef(key: current, id: v.id)) }
                .accessibilityElement(children: .ignore)
                .accessibilityAction(named: "Rename") { actions.perform(.rename, [current], shown: VariantRef(key: current, id: v.id)) }
                .accessibilityAction(named: "Make Main") {
                    if !v.isMain { actions.perform(.makeMain, [current], shown: VariantRef(key: current, id: v.id)) }
                }
                .accessibilityAction(named: "Delete") {
                    actions.perform(.deleteVariant, [current], shown: VariantRef(key: current, id: v.id))
                }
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
                       await picture(key).map(PhotoSource.keeper)?.loadPage(pixels: pixels, priority: priority, deliver: deliver)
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
        MarkStack {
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
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Images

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
            .bannerCard()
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
            .bannerCard()
        } else if showsWaiting, appLibrary.isEnabled, appLibrary.originalsWaiting > 0 {
            let what = originals(appLibrary.originalsWaiting)
            Label(appLibrary.waitingForWiFi ? "\(what) waiting for Wi-Fi to upload" : "\(what) waiting to upload",
                  systemImage: appLibrary.waitingForWiFi ? "wifi" : "arrow.up.circle")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 8)
        }
    }

    private func originals(_ n: Int) -> String { n == 1 ? "1 original" : "\(n) originals" }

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
            return n > 0 ? "Google Drive is full · \(originals(n)) waiting" : "Google Drive is full"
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
