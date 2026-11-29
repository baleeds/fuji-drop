import FujiDropKit
import SwiftUI
import TipKit
import UIKit

struct ImportView: View {
    @StateObject private var model = ImportModel()
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            ImportContent(model: model, camera: model.camera)
        }
        .reconnectOverlay(model)
        // Below every screen in the stack (and above the reconnect overlay), so saving stays
        // visible while you browse and says when it's waiting for the camera.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            SaveBar(saves: model.saves, waitingForCamera: model.connection == .reconnecting)
        }
        // Session ended or a different camera: nothing pushed belongs to it any more.
        .onChange(of: model.cameraID) { path = NavigationPath() }
    }
}

/// Navigation values.
struct DayRef: Hashable { let id: String }
struct MomentRef: Hashable { let ids: [String] }

private struct ImportContent: View {
    @ObservedObject var model: ImportModel
    @ObservedObject var camera: CameraSession
    @State private var showSettings = false

    var body: some View {
        let inSession = model.connection != .none
        Group {
            if inSession {
                DaysFeed(model: model)
            } else {
                ConnectView(camera: camera) { Task { await camera.start() } }
            }
        }
        .navigationTitle(inSession ? "Keepers" : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if inSession {
                ToolbarItem(placement: .topBarTrailing) { SettingsButton(showSettings: $showSettings) }
            }
        }
        .sheet(isPresented: $showSettings) {
            TuningView(grouper: $model.grouper, camera: model.fujiCamera, cacheUsage: model.cacheUsage, log: camera.log,
                       clearCache: model.clearCache) {
                showSettings = false
                model.endSession()
            }
            .presentationDetents([.medium, .large])
        }
        .navigationDestination(for: DayRef.self) { ref in
            MomentsFeed(model: model, dayID: ref.id, showSettings: $showSettings)
        }
        .navigationDestination(for: MomentRef.self) { ref in
            MomentViewer(model: model, ids: ref.ids)
        }
    }
}

struct SettingsButton: View {
    @Binding var showSettings: Bool
    var body: some View {
        Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }
            .accessibilityLabel("Settings")
    }
}

/// Small time + frame-count label laid over a photo.
struct PhotoLabel: View {
    let title: String
    var count: Int = 1
    /// e.g. "Bracket" or "HDR".
    var badge: String?

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
            if count > 1 {
                Image(systemName: "square.stack").imageScale(.small)
                Text("\(count)")
            }
            if let badge {
                Text("·")
                Text(badge)
            }
        }
        .font(.caption.weight(.semibold).monospacedDigit())
        .photoCapsule()
    }
}

extension View {
    /// The dark capsule used for every label laid over a photo.
    func photoCapsule() -> some View {
        foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.black.opacity(0.5), in: Capsule())
            .padding(10)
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
            .accessibilityLabel(label)
            .accessibilityAddTraits(traits)
    }

    private var badge: some View {
        ZStack {
            Circle().fill(state.color)
            Circle().strokeBorder(.white, lineWidth: 2)
            if state != .unselected {
                if count > 1 {
                    Text("\(count)").font(.caption.weight(.bold).monospacedDigit())
                } else {
                    Image(systemName: "checkmark").font(.caption.weight(.bold))
                }
            }
        }
        .foregroundStyle(.white)
        .frame(width: 28, height: 28)
        .shadow(color: .black.opacity(0.3), radius: 2)
        .padding(10)
        .contentShape(Rectangle())
    }

    private static func feedback(_ old: Kind, _ new: Kind) -> SensoryFeedback? {
        old == .unselected || new == .unselected ? .selection : nil
    }

    private var traits: AccessibilityTraits { state == .unselected ? [] : .isSelected }

    private var label: String {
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
    @ObservedObject var model: ImportModel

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
                        DayCollage(model: model, day: day)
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
        let other = skipped == 0 ? "The card has no photos." :
            "The card has \(skipped) other \(skipped == 1 ? "photo" : "photos")."
        return "Keepers works with the RAW (RAF) files Fujifilm cameras make. \(other) Set the camera's image quality to include RAW, and shoot a few."
    }
}

/// One large photo and two small ones, spread across the day, with the date over the photo.
private struct DayCollage: View {
    @ObservedObject var model: ImportModel
    let day: ImportModel.Day

    var body: some View {
        let samples = day.sampleIDs
        GeometryReader { geo in
            HStack(spacing: 2) {
                PreviewImage(shot: samples.first.flatMap { model.shots[$0] })
                    .frame(width: samples.count > 1 ? geo.size.width * 2 / 3 - 1 : geo.size.width)
                if samples.count > 1 {
                    VStack(spacing: 2) {
                        ForEach(samples.dropFirst(), id: \.self) { id in
                            PreviewImage(shot: model.shots[id])
                        }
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
                Text(day.title).font(.title3.weight(.semibold))
                Text(subtitle).font(.caption)
            }
            .foregroundStyle(.white)
            .padding(14)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .contentShape(Rectangle())
    }

    private var subtitle: String {
        let shots = day.shotIDs.count == 1 ? "1 shot" : "\(day.shotIDs.count) shots"
        let selected = model.selected(in: day.shotIDs).count
        return [shots, selected > 0 ? "\(selected) saved" : nil, model.dayTimeSpan(day)]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - Moments of one day

private struct MomentsFeed: View {
    @ObservedObject var model: ImportModel
    let dayID: String
    @Binding var showSettings: Bool
    /// Only moments with a saved frame: a last look at the day's picks.
    @State private var savedOnly = false

    var body: some View {
        if model.hasDay(dayID) { feed } else { NotOnCardView() }
    }

    private var feed: some View {
        // Merged HDR frames are in the moments but not in the day's order.
        let savedCount = model.selected(in: model.moments.flatMap { $0 }).count
        let moments = savedOnly ? model.moments.filter { !model.selected(in: $0).isEmpty } : model.moments
        return ScrollView {
            TipView(SaveTip())
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            LazyVStack(spacing: 3) {
                ForEach(moments, id: \.first) { ids in
                    NavigationLink(value: MomentRef(ids: ids)) {
                        MomentTile(model: model, ids: ids)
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

/// A moment as one full-width photo: its first selected frame, else the suggestion (the
/// middle frame until scored). The selection circle is laid over it by the feed.
private struct MomentTile: View {
    @ObservedObject var model: ImportModel
    let ids: [String]

    var body: some View {
        let hero = model.hero(of: ids)
        PreviewImage(shot: model.shots[hero])
            .aspectRatio(model.aspect(hero), contentMode: .fit)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .bottomLeading) {
                PhotoLabel(title: model.timeLabel(of: ids), count: ids.count, badge: model.bracketLabel(of: ids))
            }
            .contentShape(Rectangle())
    }
}

// MARK: - Connect

/// The first screen: what the app does, how to plug the camera in, and the connect button.
/// While connecting it shows where things are up to; on failure, what to do next.
private struct ConnectView: View {
    @ObservedObject var camera: CameraSession
    let connect: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var catalogStart: Date?

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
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
            Spacer(minLength: 24)
            if showsSteps { steps }
            Spacer(minLength: 24)
            status
                .frame(minHeight: 110, alignment: .top)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 8)
        .animation(.default, value: camera.phase)
        .onChange(of: camera.phase) {
            if case .loadingCatalog = camera.phase, catalogStart == nil { catalogStart = Date() }
            if camera.phase == .idle { catalogStart = nil }
        }
    }

    /// Plugging-in help, until the camera turns up.
    private var showsSteps: Bool {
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
        switch camera.phase {
        case .idle:
            Button(action: connect) {
                Text("Connect camera").font(.headline).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        case .failed(let reason):
            VStack(spacing: 12) {
                Label(reason, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack {
                    if camera.contentsDenied {
                        Button("Open Settings") { openURL(URL(string: UIApplication.openSettingsURLString)!) }
                            .buttonStyle(.bordered)
                    }
                    Button("Try again", action: connect).buttonStyle(.borderedProminent)
                }
                .controlSize(.large)
            }
        default:
            VStack(spacing: 10) {
                ProgressView()
                Text(waitingText).font(.headline).multilineTextAlignment(.center)
                if case .loadingCatalog = camera.phase {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text(catalogProgress)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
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

    /// "412 files · 6 s": a running count, since iOS can't tell us the total up front.
    private var catalogProgress: String {
        let elapsed = catalogStart.map { Int(Date().timeIntervalSince($0)) } ?? 0
        let files = camera.files.count == 1 ? "1 file" : "\(camera.files.count) files"
        return "\(files) found · \(elapsed) s"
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
