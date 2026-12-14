import AppKit
import LightsmithKit
import SwiftUI

/// Import on the Mac (docs/DESKTOP-PLAN.md › Import and culling): connect a camera or open a
/// card or folder, then pick a day in the sidebar to cull it. Culling is the import: what you
/// keep goes into the library as you go.
struct ImportScreen: View {
    @ObservedObject var model: CullingModel
    @ObservedObject var camera: CameraSession
    let openDay: (String) -> Void

    var body: some View {
        Group {
            if model.connection == .none {
                connect
            } else {
                days
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var connect: some View {
        VStack(spacing: 18) {
            Image(systemName: "camera").font(.system(size: 44)).foregroundStyle(.secondary)
            Text("Import").font(.title2.weight(.semibold))
            Text(cameraStatus).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
            if let status = model.fileStatus {
                ProgressView(status.isEmpty ? "Finding RAWs…" : status)
                Button("Stop") { model.cancelFileImport() }
            } else {
                Button("Open Card or Folder…") { ImportActions.openFolder(model) }
                    .buttonStyle(.borderedProminent)
            }
            if let message = model.fileMessage { Text(message).foregroundStyle(.orange) }
        }
        .padding(40)
        .onAppear { camera.startIfAllowed() }
    }

    private var connectHelp: String { "or open a card in a card reader. \(Cameras.usbSetup)" }

    private var cameraStatus: String {
        switch camera.phase {
        case .idle, .waitingForAuthorization: return "Connect the camera with its cable and turn it on, " + connectHelp
        case .searching: return "Looking for the camera… Connect it with its cable and turn it on, " + connectHelp
        case .opening(let name): return "Opening \(name)…"
        case .loadingCatalog(let name): return "Reading what's on \(name)…"
        case .ready(let name): return "\(name) is connected."
        case .failed(let reason): return reason
        }
    }

    /// The card at a glance: what's on it, a button to start on the newest day not culled yet,
    /// and each day as a collage (as in the sidebar, larger).
    private var days: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.sourceTitle).font(.largeTitle.weight(.semibold))
                        Text(summary).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let next = nextDay {
                        Button { openDay(next.id) } label: {
                            Label("Cull \(next.title)", systemImage: "play.fill").padding(.horizontal, 4)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .help("Opens the newest day you haven't kept anything from yet.")
                    }
                }
                Text("Pick a day to cull. Keep the frames you want: they go into your library as you go. Opening a day copies its RAWs to this Mac, the moment on screen first; days you don't open aren't copied.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 280, maximum: 420), spacing: 14)], spacing: 14) {
                    ForEach(model.days) { day in
                        let kept = keptByDay[day.id] ?? 0
                        DayCollage(title: day.title, subtitle: subtitle(day), samples: day.sampleIDs, style: .overview) { id in
                            ShotThumbnail(thumbnail: id.flatMap { model.shots[$0]?.thumbnail })
                        }
                        .overlay(alignment: .topTrailing) {
                            if kept > 0 {
                                Label("\(kept) kept", systemImage: "checkmark.circle.fill")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(.green.opacity(0.85), in: Capsule())
                                    .foregroundStyle(.white)
                                    .padding(8)
                            }
                        }
                        .onTapGesture { openDay(day.id) }
                        .help("Cull \(day.title)")
                    }
                }
            }
            .padding(24)
        }
    }

    /// Frames kept on each day, worked out once per redraw.
    private var keptByDay: [String: Int] {
        Dictionary(model.days.map { ($0.id, model.keptCount(in: $0.shotIDs)) }, uniquingKeysWith: { a, _ in a })
    }

    /// "1,011 shots over 11 days · 86 kept".
    private var summary: String {
        let shots = model.days.reduce(0) { $0 + $1.shotIDs.count }
        let kept = keptByDay.values.reduce(0, +)
        let days = model.days.count == 1 ? "1 day" : "\(model.days.count) days"
        return ["\(shots.formatted()) shots over \(days)", kept > 0 ? "\(kept) kept" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    /// The newest day with nothing kept yet (days are newest first).
    private var nextDay: CullingModel.Day? {
        model.days.first { !$0.shotIDs.contains(where: model.isSelected) }
    }

    /// "60 shots · 9:12 AM – 5:40 PM" (the kept count is the badge).
    private func subtitle(_ day: CullingModel.Day) -> String {
        [CullingModel.shotsLabel(day), model.dayTimeSpan(day)].compactMap { $0 }.joined(separator: " · ")
    }
}

extension CullingModel {
    /// The card or camera's name: the folder opened, else the camera device's.
    var sourceTitle: String {
        switch source {
        case .files(let name): return name
        default: return cameraID ?? "Camera"
        }
    }

    /// "60 shots", "1 shot".
    static func shotsLabel(_ day: Day) -> String {
        day.shotIDs.count == 1 ? "1 shot" : "\(day.shotIDs.count) shots"
    }
}

/// Opening and ejecting, shared by the sidebar, the import screen and the toolbar.
@MainActor
enum ImportActions {
    /// Opens a card (in a card reader) or any folder of RAWs, with its subfolders.
    static func openFolder(_ model: CullingModel) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.message = "Choose the card (or its DCIM folder), or any folder of RAWs."
        panel.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.importFiles([url], folder: true)
    }

    /// Ends the session: the day's copies that weren't kept go, and a card it was read from
    /// (a removable volume) is ejected.
    static func eject(_ model: CullingModel) {
        let volume = model.scopedURLs.lazy.compactMap { url -> URL? in
            guard let volume = try? url.resourceValues(forKeys: [.volumeURLKey]).volume,
                  (try? volume.resourceValues(forKeys: [.volumeIsRemovableKey]).volumeIsRemovable) == true else { return nil }
            return volume
        }.first
        model.endSession()
        if let volume { try? NSWorkspace.shared.unmountAndEjectDevice(at: volume) }
    }
}
