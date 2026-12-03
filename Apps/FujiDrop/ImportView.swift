import FujiDropKit
import SwiftUI
import TipKit
import UIKit
import UniformTypeIdentifiers

/// Owns the app's two models for the life of the window.
@MainActor
private final class AppState: ObservableObject {
    let model = CullingModel.iPhone()
    lazy var library = LibraryModel(model: model)
}

/// Which photos the browser shows: your keepers, or the camera's card.
enum BrowseMode: Hashable { case library, camera }

/// The app: the Library (what you've kept) by default, and the camera's card when one is
/// plugged in, switched with Library | Camera at the top of the days screen. Each side keeps
/// its own place. Saving carries on whichever side is showing, with the SaveBar under both.
struct RootView: View {
    @StateObject private var app = AppState()

    var body: some View {
        RootContent(model: app.model, library: app.library, camera: app.model.camera)
    }
}

/// Navigation values.
struct DayRef: Hashable { let id: String }
struct MomentRef: Hashable { let ids: [String] }

private struct RootContent: View {
    @ObservedObject var model: CullingModel
    /// Not observed here: the Library screens observe it themselves.
    let library: LibraryModel
    @ObservedObject var camera: CameraSession
    @State private var mode = BrowseMode.library
    @State private var libraryPath = NavigationPath()
    @State private var cameraPath = NavigationPath()
    @State private var showSettings = false
    @State private var showConnect = false
    /// The camera whose "connected" banner was closed, so it stays closed for that session.
    @State private var bannerClosedFor: String?

    private var inSession: Bool { model.connection != .none }

    var body: some View {
        Group {
            if mode == .camera, inSession {
                NavigationStack(path: $cameraPath) {
                    DaysFeed(model: model)
                        .navigationBarTitleDisplayMode(.inline)
                        .reconnectOverlay(model)
                        .toolbar { toolbar }
                        .navigationDestination(for: DayRef.self) { ref in
                            MomentsFeed(model: model, dayID: ref.id, showSettings: $showSettings)
                                .reconnectOverlay(model)
                        }
                        .navigationDestination(for: MomentRef.self) { ref in
                            MomentViewer(model: model, ids: ref.ids).reconnectOverlay(model)
                        }
                }
            } else {
                NavigationStack(path: $libraryPath) {
                    LibraryDaysFeed(library: library, model: model, camera: camera,
                                    bannerClosedFor: $bannerClosedFor,
                                    connect: { showConnect = true },
                                    showCard: { mode = .camera })
                        .toolbar { toolbar }
                        .navigationDestination(for: LibraryDayRef.self) { ref in
                            LibraryMomentsFeed(library: library, dayID: ref.id)
                        }
                        .navigationDestination(for: LibraryMomentRef.self) { ref in
                            LibraryViewer(library: library, ids: ref.ids)
                        }
                }
            }
        }
        // Below every screen (and above the reconnect overlay), so saving stays visible
        // while you browse either side and says when it's waiting for the camera.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            SaveBar(saves: model.saves, waitingForCamera: model.connection == .reconnecting)
        }
        .libraryExports()
        .sheet(isPresented: $showSettings) {
            TuningView(grouper: $model.grouper, camera: model.fujiCamera, cacheUsage: model.cacheUsage, log: camera.log,
                       clearCache: model.clearCache,
                       disconnectTitle: model.source == .camera ? "Disconnect camera" : "Close phone photos",
                       disconnect: inSession ? {
                           showSettings = false
                           model.endSession()
                       } : nil,
                       savedAssetIDs: Array(model.saved.values))
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showConnect) {
            ConnectView(camera: camera, phoneStatus: model.fileStatus, phoneMessage: model.fileMessage,
                        connect: { Task { await camera.start() } },
                        pickedOnPhone: { urls, folder in model.importFiles(urls, folder: folder) },
                        cancelPhone: model.cancelFileImport)
                .presentationDragIndicator(.visible)
        }
        .onChange(of: model.connection) { old, new in
            if new == .none {
                mode = .library
                cameraPath = NavigationPath()
            } else if old == .none, showConnect {
                // Connected from the Connect sheet: straight to the card.
                showConnect = false
                mode = .camera
            }
        }
        // Session ended or a different camera: nothing pushed on the camera side belongs to it.
        .onChange(of: model.cameraID) { cameraPath = NavigationPath() }
        .task {
            camera.startIfAllowed()
            await library.start()
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            if inSession {
                Picker("Show", selection: $mode) {
                    Text("Library").tag(BrowseMode.library)
                    Text(model.source == .camera ? "Camera" : "Phone").tag(BrowseMode.camera)
                }
                .pickerStyle(.segmented)
                .frame(width: 200)
            } else {
                Text("Keepers").font(.headline)
            }
        }
        if !inSession {
            ToolbarItem(placement: .topBarLeading) {
                Button { showConnect = true } label: { Image(systemName: "square.and.arrow.down") }
                    .accessibilityLabel("Import")
            }
        } else if model.source != .camera {
            // Phone photos: closing goes back to the Library, where Import picks again.
            ToolbarItem(placement: .topBarLeading) {
                Button("Close phone photos", systemImage: "xmark") { model.endSession() }
                    .labelStyle(.iconOnly)
            }
        }
        ToolbarItem(placement: .topBarTrailing) { SettingsButton(showSettings: $showSettings) }
    }
}

struct SettingsButton: View {
    @Binding var showSettings: Bool
    var body: some View {
        Button { showSettings = true } label: { Image(systemName: "gearshape") }
            .accessibilityLabel("Settings")
    }
}

/// Small time + frame-count label laid over a photo.
struct PhotoLabel: View {
    let title: String
    var count: Int = 1
    /// e.g. "Bracket", "Burst" or "Merged".
    var badge: String?
    /// A symbol before the badge (a warning).
    var badgeSymbol: String?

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
        .photoCapsule()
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

/// The save control in a photo's top-left corner: an empty ring, blue once tapped (saving),
/// green once it's in Photos. `count` above 1 shows how many frames of a moment are saved.
/// Shown to people as "saved": tapping saves to Photos, and un-tapping a saved frame asks
/// to delete it from Photos.
struct SelectionCircle: View {
    enum Kind {
        case unselected, selected, saved

        /// Blue while saving, green once in Photos (also used under filmstrip frames).
        var color: Color {
            switch self {
            case .unselected: return .black.opacity(0.25)
            case .selected: return .blue
            case .saved: return .green
            }
        }
    }

    let state: Kind
    var count = 0
    let toggle: () -> Void

    // Split into pieces: as one expression it times out Xcode 26.6's type checker.
    var body: some View {
        Button(action: toggle) { badge }
            .buttonStyle(.plain)
            // A tick when you keep or un-keep a photo; saving finishing in the background is silent.
            .sensoryFeedback(trigger: state, Self.feedback)
            .accessibilityLabel(saveLabel)
            .accessibilityAddTraits(traits)
    }

    private var badge: some View {
        CheckBadge(fill: state.color, checked: state != .unselected, count: count)
            .padding(10)
            .contentShape(Rectangle())
    }

    private static func feedback(_ old: Kind, _ new: Kind) -> SensoryFeedback? {
        old == .unselected || new == .unselected ? .selection : nil
    }

    private var traits: AccessibilityTraits { state == .unselected ? [] : .isSelected }

    private var saveLabel: String {
        switch state {
        case .unselected: return "Save to Photos"
        case .selected: return count > 1 ? "\(count) saved, still saving" : "Saving to Photos"
        case .saved: return count > 1 ? "\(count) saved in Photos" : "Saved in Photos"
        }
    }
}

/// Why a frame is probably not the best, e.g. "Soft focus · Eyes closed".
struct FlawTip: View {
    let flaws: [BestShot.Flaw]

    var body: some View {
        if !flaws.isEmpty {
            Label(flaws.map(\.title).joined(separator: " · "), systemImage: "exclamationmark.triangle.fill")
                .font(.caption.weight(.semibold))
                .photoCapsule()
        }
    }
}

/// Marks the suggested frame of a moment (until the owner picks one), or the favourite in compare.
struct SuggestedBadge: View {
    var label = "Suggested"

    var body: some View {
        Image(systemName: "star.fill")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.yellow)
            .padding(7)
            .background(.black.opacity(0.45), in: Circle())
            .padding(10)
            .accessibilityLabel(label)
    }
}

/// First-run help for the one control that matters: the circle saves to Photos.
struct SaveTip: Tip {
    var title: Text { Text("Tap the circle to keep a photo") }
    var message: Text? {
        Text("It's saved to Photos as RAW+JPEG. Tap a moment to see every frame; the star marks the one that looks best.")
    }
    var image: Image? { Image(systemName: "checkmark.circle") }
}

// MARK: - Days

private struct DaysFeed: View {
    @ObservedObject var model: CullingModel

    var body: some View {
        ScrollView {
            if model.days.isEmpty, model.connection == .connected {
                ContentUnavailableView("No Fujifilm RAW files",
                                       systemImage: "photo.badge.exclamationmark",
                                       description: Text(emptyMessage))
                    .padding(.top, 80)
            }
            LazyVStack(spacing: 14) {
                ForEach(model.days) { day in
                    NavigationLink(value: DayRef(id: day.id)) {
                        CameraDayCollage(model: model, day: day)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 16)
        }
        .onAppear { model.loadDaySamples() }
    }

    private var emptyMessage: String {
        let skipped = model.skippedNonRAW
        if case .files(let name) = model.source {
            let other = skipped == 0 ? "" : " It has \(skipped) other \(skipped == 1 ? "photo" : "photos")."
            return "Keepers works with the RAW (RAF) files Fujifilm cameras make, and \(name) has none.\(other)"
        }
        let other = skipped == 0 ? "The card has no photos." :
            "The card has \(skipped) other \(skipped == 1 ? "photo" : "photos")."
        return "Keepers works with the RAW (RAF) files Fujifilm cameras make. \(other) Set the camera's image quality to include RAW, and shoot a few."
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

/// A day on the card: how many shots, how many saved, and when.
private struct CameraDayCollage: View {
    @ObservedObject var model: CullingModel
    let day: CullingModel.Day

    var body: some View {
        DayCollage(title: day.title, subtitle: subtitle, samples: day.sampleIDs) { id in
            PreviewImage(shot: id.flatMap { model.shots[$0] })
        }
    }

    private var subtitle: String {
        let shots = day.shotIDs.count == 1 ? "1 shot" : "\(day.shotIDs.count) shots"
        let selected = model.selected(in: day.shotIDs).count
        return [shots, selected > 0 ? "\(selected) saved" : nil, model.dayTimeSpan(day)]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - Moments of one day

/// One day on the card: one full-width photo per moment, with the save circle on each.
private struct MomentsFeed: View {
    @ObservedObject var model: CullingModel
    let dayID: String
    @Binding var showSettings: Bool
    /// Only moments with a saved frame: a last look at the day's picks.
    @State private var savedOnly = false

    var body: some View {
        if model.hasDay(dayID) { feed } else { NotOnCardView() }
    }

    private var feed: some View {
        // Merged frames are in the moments but not in the day's order.
        let savedCount = model.selected(in: model.moments.flatMap { $0 }).count
        let moments = savedOnly ? model.moments.filter { !model.selected(in: $0).isEmpty } : model.moments
        return ScrollView {
            TipView(SaveTip())
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            LazyVStack(spacing: 3) {
                ForEach(moments, id: \.first) { ids in
                    NavigationLink(value: MomentRef(ids: ids)) {
                        let hero = model.hero(of: ids)
                        MomentTile(aspect: model.shots[hero]?.thumbnailImage.map { $0.size.width / $0.size.height },
                                   title: model.timeLabel(of: ids), count: ids.count,
                                   badge: model.bracketLabel(of: ids)) {
                            PreviewImage(shot: model.shots[hero])
                        }
                    }
                    .buttonStyle(.plain)
                    // Outside the link, so tapping the circle selects instead of opening.
                    .overlay(alignment: .topLeading) {
                        let hero = model.hero(of: ids)
                        SelectionCircle(state: model.selectionState(hero),
                                        count: model.selected(in: ids).count) {
                            model.toggleSelection(hero)
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if model.dayProcessed < model.order.count { progress }
        }
        .navigationTitle(model.days.first { $0.id == dayID }?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if savedCount > 0 || savedOnly {
                Button {
                    savedOnly.toggle()
                } label: {
                    Label("\(savedCount) saved",
                          systemImage: savedOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        .labelStyle(.titleAndIcon)
                }
                .accessibilityHint(savedOnly ? "Shows every moment again" : "Shows only moments with saved photos")
            }
            SettingsButton(showSettings: $showSettings)
        }
        // Nothing left to show: back to every moment.
        .onChange(of: savedCount) {
            if savedCount == 0 { savedOnly = false } else { SaveTip().invalidate(reason: .actionPerformed) }
        }
        .onAppear { if model.selectedDayID != dayID { model.select(dayID: dayID) } }
    }

    private var progress: some View {
        VStack(spacing: 4) {
            ProgressView(value: Double(model.dayProcessed), total: Double(max(model.order.count, 1)))
            Text(progressText).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private var progressText: String {
        var text = "Reading previews \(model.dayProcessed) of \(model.order.count)"
        if let left = model.previewTimeRemaining {
            text += left < 60 ? " · about \(Int(left.rounded())) s" : " · about \(Int((left / 60).rounded())) min"
        }
        return text
    }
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

// MARK: - Connect

/// The Connect sheet: what the app does, how to plug the camera in, and the connect button,
/// or RAFs already on the phone. While connecting it shows where things are up to; on failure,
/// what to do next.
private struct ConnectView: View {
    @ObservedObject var camera: CameraSession
    /// Progress while finding RAFs on the phone; nil when not scanning.
    let phoneStatus: String?
    /// Why the last phone pick didn't open.
    let phoneMessage: String?
    let connect: () -> Void
    /// Picked URLs, and whether they're folders (searched with subfolders) or files.
    let pickedOnPhone: ([URL], Bool) -> Void
    let cancelPhone: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var showPicker = false
    @State private var pickFolder = true

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            KeepersIntro()
            Spacer(minLength: 24)
            if showsSteps { steps }
            Spacer(minLength: 24)
            status
                .frame(minHeight: 110, alignment: .top)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 8)
        .animation(.default, value: camera.phase)
        .animation(.default, value: phoneStatus)
        .fileImporter(isPresented: $showPicker, allowedContentTypes: pickFolder ? [.folder] : [.rawImage],
                      allowsMultipleSelection: !pickFolder) { result in
            switch result {
            case .success(let urls) where !urls.isEmpty: pickedOnPhone(urls, pickFolder)
            case .success: break
            case .failure(let error): camera.record("Phone picker failed: \(error.localizedDescription)")
            }
        }
    }

    /// RAFs already on the phone (Files: On My iPhone, iCloud Drive, a card reader or USB
    /// drive): a whole folder with its subfolders, or individual files.
    private var phoneMenu: some View {
        Menu {
            Button("Folder (with subfolders)", systemImage: "folder") { pick(folder: true) }
            Button("Individual files", systemImage: "doc.on.doc") { pick(folder: false) }
        } label: {
            Text("Choose RAFs on this iPhone").font(.subheadline)
        }
    }

    private func pick(folder: Bool) {
        pickFolder = folder
        showPicker = true
    }

    /// Plugging-in help, until the camera turns up.
    private var showsSteps: Bool {
        if phoneStatus != nil { return false }
        switch camera.phase {
        case .idle, .waitingForAuthorization, .searching, .failed: return true
        default: return false
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 14) {
            ConnectStep(number: 1, title: "Set the camera's USB mode to USB CARD READER",
                        detail: "It's called MTP(PTP) on older bodies like the X-T1.")
            ConnectStep(number: 2, title: "Plug it into your iPhone",
                        detail: "Use a cable that carries data, not just charge.")
            ConnectStep(number: 3, title: "Turn the camera on", detail: nil)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.quinary, in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder private var status: some View {
        if let phoneStatus {
            VStack(spacing: 10) {
                ProgressView()
                Text("Finding RAFs on this iPhone…").font(.headline)
                if !phoneStatus.isEmpty {
                    Text(phoneStatus).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                Button("Cancel", role: .cancel, action: cancelPhone).buttonStyle(.bordered)
            }
        } else {
            VStack(spacing: 12) {
                if let phoneMessage {
                    Label(phoneMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                cameraStatus
            }
        }
    }

    @ViewBuilder private var cameraStatus: some View {
        switch camera.phase {
        case .idle:
            VStack(spacing: 14) {
                Button(action: connect) {
                    Text("Connect Camera").font(.headline).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                phoneMenu
            }
        case .failed(let reason):
            VStack(spacing: 12) {
                Label(reason, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack {
                    if camera.contentsDenied {
                        Button("Open Settings") { openURL.settings() }
                            .buttonStyle(.bordered)
                    }
                    Button("Try Again", action: connect).buttonStyle(.borderedProminent)
                }
                .controlSize(.large)
                phoneMenu
            }
        default:
            VStack(spacing: 10) {
                ProgressView()
                Text(waitingText).font(.headline).multilineTextAlignment(.center)
                if case .loadingCatalog = camera.phase {
                    Text(catalogProgress)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                // The search starts at launch once allowed, so with no camera plugged in this
                // is where the sheet sits: the phone stays an option.
                if camera.phase == .searching { phoneMenu.padding(.top, 4) }
            }
        }
    }

    private var waitingText: String {
        switch camera.phase {
        case .waitingForAuthorization: return "Waiting for your OK…"
        case .searching: return "Looking for your camera…"
        default: return camera.phase.statusText
        }
    }

    /// "412 files found": a running count, since iOS can't tell us the total up front.
    private var catalogProgress: String {
        (camera.files.count == 1 ? "1 file" : "\(camera.files.count) files") + " found"
    }
}

private struct ConnectStep: View {
    let number: Int
    let title: String
    let detail: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(number)")
                .font(.subheadline.weight(.bold).monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(Color.accentColor, in: Circle())
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                if let detail {
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
