import AppKit
import FujiDropKit
import SwiftUI

/// Import on the Mac (docs/DESKTOP-PLAN.md › Import and culling): connect the X-T1 or open a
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
                ProgressView(status.isEmpty ? "Finding RAFs…" : status)
                Button("Stop") { model.cancelFileImport() }
            } else {
                Button("Open Card or Folder…", action: ImportActions.openFolder)
                    .buttonStyle(.borderedProminent)
            }
            if let message = model.fileMessage { Text(message).foregroundStyle(.orange) }
        }
        .padding(40)
        .onAppear { camera.startIfAllowed() }
    }

    private var cameraStatus: String {
        switch camera.phase {
        case .idle, .waitingForAuthorization: return "Connect the X-T1 with its cable and turn it on, or open a card in a card reader."
        case .searching: return "Looking for the X-T1… Connect it with its cable and turn it on (USB mode: USB card reader). Or open a card in a card reader."
        case .opening(let name): return "Opening \(name)…"
        case .loadingCatalog(let name): return "Reading what's on \(name)…"
        case .ready(let name): return "\(name) is connected."
        case .failed(let reason): return reason
        }
    }

    private var days: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose a day to cull").font(.title2.weight(.semibold))
            Text("Opening a day starts copying its RAFs, the moment on screen first. Days you don't open aren't copied.")
                .foregroundStyle(.secondary)
            List(model.days) { day in
                HStack {
                    Text(day.title)
                    Spacer()
                    Text("\(model.selected(in: day.shotIDs).count) kept of \(day.shotIDs.count)").foregroundStyle(.secondary).monospacedDigit()
                }
                .contentShape(Rectangle())
                .onTapGesture { openDay(day.id) }
            }
        }
        .padding(24)
    }
}

/// Opening and ejecting, shared by the sidebar, the import screen and the toolbar.
@MainActor
enum ImportActions {
    /// Opens a card (in a card reader) or any folder of RAFs, with its subfolders.
    static func openFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.message = "Choose the card (or its DCIM folder), or any folder of RAFs."
        panel.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openedFolder = url
        CullingModel.mac.importFiles([url], folder: true)
    }

    /// The folder last opened, to eject its card.
    static var openedFolder: URL?

    /// Ends the session: the day's copies that weren't kept go, and a card is ejected.
    static func eject() {
        let model = CullingModel.mac
        let wasFiles = model.source != nil && model.source != .camera
        model.endSession()
        guard wasFiles, let folder = openedFolder,
              let volume = try? folder.resourceValues(forKeys: [.volumeURLKey]).volume,
              (try? volume.resourceValues(forKeys: [.volumeIsRemovableKey]).volumeIsRemovable) == true else { return }
        openedFolder = nil
        try? NSWorkspace.shared.unmountAndEjectDevice(at: volume)
    }
}
