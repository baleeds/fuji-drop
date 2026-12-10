import AuthenticationServices
import FujiDropKit
import SwiftUI
import UIKit

/// Settings. Moment grouping is a preset (Fewer / Balanced / More moments); the thresholds
/// behind it show with "Show grouping details". Changes regroup the open day immediately.
struct TuningView: View {
    @Binding var grouper: MomentGrouper
    /// Settings › Save RAW as offers DNG: no session yet, or a camera in it can take it.
    let offersDNG: Bool
    /// The session's cameras that save their own RAW whatever the setting ("Nikon D7200").
    let camerasWithoutDNG: [String]
    let cacheUsage: PreviewCache.Usage
    let log: [CameraSession.LogLine]
    let clearCache: () -> Void
    /// Ends the camera session; nil when there isn't one.
    var disconnectTitle = "Disconnect camera"
    let disconnect: (() -> Void)?
    /// Keepers saved (key: Photos asset id, or the key itself for a library keep), for
    /// Developer › Export edits for Auto.
    var saved: [String: String] = [:]
    @AppStorage("showGroupingDetails") private var showDetails = false
    @AppStorage(SaveFormat.key) private var saveFormat = SaveFormat.raf
    @AppStorage(SaveFormat.keepRAFKey) private var keepRAF = false
    @State private var confirmClear = false
    @State private var exportStatus: String?
    @State private var exporting = false
    @ObservedObject private var appLibrary = AppLibrary.shared
    @Environment(\.dismiss) private var dismiss

    /// "the Nikon D7200", "the Nikon D5200 and Nikon D7200", or "these cameras" outside a session.
    private var withoutDNG: String {
        camerasWithoutDNG.isEmpty ? "these cameras" : "the " + ListFormatter.localizedString(byJoining: camerasWithoutDNG)
    }

    /// Not while an export runs, and only with edits to read (Photos' or the library's).
    private var canExport: Bool { !exporting && !(saved.isEmpty && appLibrary.library == nil) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Moments", selection: preset) {
                        Text("Fewer").tag(MomentGrouper.Preset?.some(.fewer))
                        Text("Balanced").tag(MomentGrouper.Preset?.some(.balanced))
                        Text("More").tag(MomentGrouper.Preset?.some(.more))
                    }
                    .pickerStyle(.segmented)
                    Toggle("Show grouping details", isOn: $showDetails)
                } header: {
                    Text("Moments")
                } footer: {
                    Text(presetDescription)
                }
                if showDetails { details }
                if offersDNG {
                    savingSection
                } else {
                    Section {
                        LabeledContent("Save RAW as", value: "RAF (original)")
                    } header: {
                        Text("Saving")
                    } footer: {
                        Text("Saves the camera's own RAW with a JPEG. DNG saving and Merge need an X-Trans sensor, which \(withoutDNG) \(camerasWithoutDNG.count == 1 ? "doesn't" : "don't") have.")
                    }
                }
                Section {
                    LabeledContent("Saved previews",
                                   value: "\(cacheUsage.files) · \(ByteCountFormatter.string(fromByteCount: cacheUsage.bytes, countStyle: .file))")
                    Button("Clear saved previews", role: .destructive) { confirmClear = true }
                        .disabled(cacheUsage.files == 0)
                } header: {
                    Text("Storage")
                } footer: {
                    Text("Previews and each shot's analysis (grouping, scores, faces) are kept so reconnecting is instant. Clearing them makes everything be read and measured again. Ones unused for 30 days are removed automatically, and the total is capped at 500 MB. iOS may also clear them when storage is low.")
                }
                LibrarySettingsSection(appLibrary: appLibrary)
                Section {
                    Button(exporting ? "Exporting…" : "Export Edits for Auto") { exportEdits(allStocks: false) }
                        .disabled(!canExport)
                    Button("Back Up All Edits") { exportEdits(allStocks: true) }
                        .disabled(!canExport)
                } header: {
                    Text("Developer")
                } footer: {
                    Text(exportStatus ?? "Export writes the RAW and settings of every Keepers edit on Neutral, in the Keepers Library and in Photos, into the app's Documents/AutoExport, for Auto's contact sheets on the Mac. Back up writes every Keepers edit on any stock into Documents/EditBackup.")
                }
                LibraryDeveloperSection(appLibrary: appLibrary)
                Section {
                    NavigationLink("Log (\(log.count))") { LogView(log: log) }
                    NavigationLink("Acknowledgements") { AcknowledgementsView() }
                    if let disconnect {
                        Button(disconnectTitle, role: .destructive, action: disconnect)
                    }
                }
            }
            .confirmationDialog("Clear saved previews?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Clear", role: .destructive, action: clearCache)
            } message: {
                Text("They'll be read again next time.")
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    /// Developer: the owner's Neutral edits as ground truth for Auto (`docs/AUTO-PLAN.md`).
    /// `allStocks`: a backup of every edit (any stock) into Documents/EditBackup, instead of
    /// Auto's Neutral ground truth into Documents/AutoExport.
    private func exportEdits(allStocks: Bool) {
        exporting = true
        let saved = saved
        let stock = allStocks ? nil : StockLibrary.standardID
        let folder = URL.documentsDirectory.appendingPathComponent(allStocks ? "EditBackup" : "AutoExport", isDirectory: true)
        Task {
            // Emptied off the main thread: a backup folder can hold hundreds of RAWs.
            await Task.detached {
                try? FileManager.default.removeItem(at: folder)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }.value
            let report: @Sendable (String) -> (Int, Int) -> Void = { source in
                { done, total in Task { @MainActor in exportStatus = "\(source): exporting \(done) of \(total)…" } }
            }
            // The library first; then keepers still only in Photos (not yet moved into it), and
            // those moved in unedited (a Photos edit Keepers couldn't read stays in Photos).
            var r = await appLibrary.exportEdits(stock: stock, into: folder, progress: report("Library"))
            let inLibrary = (await appLibrary.library?.keys ?? []).subtracting(r.uneditedInLibrary)
            let photos = saved.filter { $0.value != $0.key && !inLibrary.contains($0.key) }
            r.notEdited -= photos.keys.filter(r.uneditedInLibrary.contains).count   // Photos counts them now
            let photosIDs = photos.map(\.value)
            r = await PhotoEditor.exportEdits(assetIDs: photosIDs, stock: stock, into: folder, adding: r,
                                              progress: report("Photos"))
            var status = allStocks
                ? "Backed up \(r.exported) edits; skipped \(r.older) from before the film engine, \(r.notEdited) unedited."
                : "Exported \(r.exported) on Neutral; skipped \(r.otherStock) on other stocks, \(r.older) from before the film engine, \(r.notEdited) unedited."
            if r.jpegs > 0 { status += " \(r.jpegs) JPEG keepers left out (Auto reads RAWs)." }
            if r.waitingForWiFi > 0 { status += " \(r.waitingForWiFi) originals in Google Drive waiting for Wi-Fi (Use Cellular Data is off)." }
            if !r.failed.isEmpty { status += " Failed: " + r.failed.joined(separator: "; ") }
            exportStatus = status
            exporting = false
        }
    }

    private var savingSection: some View {
        Section {
            Picker("Save RAW as", selection: $saveFormat) {
                Text("RAF (original)").tag(SaveFormat.raf)
                Text("DNG (sharper detail)").tag(SaveFormat.dng)
            }
            if saveFormat == .dng {
                Toggle("Also keep RAF files", isOn: $keepRAF)
            }
        } header: {
            Text("Saving")
        } footer: {
            Text(saveFormat == .raf
                 ? "Saves the camera's RAF with a JPEG, as Photos imports from a camera."
                 : "Converts each photo on the phone (a few seconds): sharper fine detail and less false colour than Apple's RAW engine, with a JPEG from the same conversion. Photos keeps one RAW per photo, so the RAF isn't in Photos; turn on Also keep RAF files to copy originals to Keepers' folder in the Files app. Fujifilm camera profiles in Lightroom may not apply to the DNG."
                   + (camerasWithoutDNG.isEmpty ? "" : " Photos from \(withoutDNG) save their own RAW: DNG needs an X-Trans sensor."))
        }
    }

    /// The thresholds behind the presets, for fine-tuning ("Custom" when they match none).
    @ViewBuilder private var details: some View {
        Section {
            row("Burst gap", value: $grouper.burstGap, range: 0.5...10, step: 0.5, format: "%.1f s")
            row("Split above Δ", value: float($grouper.splitDistance), range: 0.1...1.5, step: 0.05, format: "%.2f")
        } header: {
            Text(grouper.preset == nil ? "Custom: frames close in time" : "Frames close in time")
        } footer: {
            Text("Frames within the burst gap stay together unless they look more different than the split distance.")
        }
        Section {
            row("Join gap", value: $grouper.joinGap, range: 10...900, step: 10, format: "%.0f s")
            row("Join below Δ", value: float($grouper.joinDistance), range: 0.05...1.0, step: 0.05, format: "%.2f")
        } header: {
            Text("Frames further apart")
        } footer: {
            Text("Frames up to the join gap apart rejoin a moment only if they look this similar.")
        }
        Section {
            Button("Reset to Balanced") { grouper = MomentGrouper(preset: .balanced) }
            LabeledContent("Current", value: summary).font(.caption.monospaced())
        } footer: {
            Text("Details also show each frame's file name, time gap and visual distance (Δ) from the previous frame.")
        }
    }

    /// The preset the grouping matches; nil (no segment) for custom values from the sliders.
    private var preset: Binding<MomentGrouper.Preset?> {
        Binding(get: { grouper.preset },
                set: { if let p = $0 { grouper = MomentGrouper(preset: p) } })
    }

    private var presetDescription: String {
        switch grouper.preset {
        case .fewer: return "Groups generously: bursts and retakes of the same scene become one moment."
        case .balanced: return "Bursts and close retakes are one moment; a new scene starts a new one."
        case .more: return "Splits finely: similar shots seconds apart stay separate moments."
        case nil: return "Custom grouping from the sliders below. Pick a preset to go back."
        }
    }

    private var summary: String {
        String(format: "burst %.1fs split %.2f join %.0fs/%.2f",
               grouper.burstGap, grouper.splitDistance, grouper.joinGap, grouper.joinDistance)
    }

    private func row(_ title: String, value: Binding<Double>, range: ClosedRange<Double>,
                     step: Double, format: String) -> some View {
        VStack(alignment: .leading) {
            LabeledContent(title, value: String(format: format, value.wrappedValue))
            Slider(value: value, in: range, step: step)
        }
    }

    private func float(_ binding: Binding<Float>) -> Binding<Double> {
        Binding(get: { Double(binding.wrappedValue) }, set: { binding.wrappedValue = Float($0) })
    }
}

/// Notices for third-party code (LibRaw, under CDDL 1.0, and the code it includes).
private struct AcknowledgementsView: View {
    var body: some View {
        List(Acknowledgements.notices) { notice in
            Section(notice.title) {
                Text(notice.text).font(.caption).textSelection(.enabled)
            }
        }
        .navigationTitle("Acknowledgements")
    }
}

/// The camera/import log, newest first, with a copy button for pasting into a bug report.
private struct LogView: View {
    let log: [CameraSession.LogLine]
    @State private var copied = false

    var body: some View {
        List(log.reversed()) { line in
            VStack(alignment: .leading, spacing: 2) {
                Text(line.date.formatted(date: .omitted, time: .standard))
                    .font(.caption2).foregroundStyle(.secondary)
                Text(line.text).font(.caption.monospaced()).textSelection(.enabled)
            }
        }
        .navigationTitle("Log")
        .toolbar {
            Button(copied ? "Copied" : "Copy") {
                let fmt = Date.FormatStyle().hour().minute().second()
                UIPasteboard.general.string = log
                    .map { "\($0.date.formatted(fmt))  \($0.text)" }
                    .joined(separator: "\n")
                copied = true
            }
        }
    }
}

/// Settings › Keepers Library: where it lives and the Google account. (Sync and cache tools
/// are under Developer, `LibraryDeveloperSection`.)
private struct LibrarySettingsSection: View {
    @ObservedObject var appLibrary: AppLibrary
    @Environment(\.webAuthenticationSession) private var webAuth
    @State private var signingIn = false
    @State private var confirmSignOut = false

    var body: some View {
        Section {
            Picker("Where", selection: Binding(get: { appLibrary.storeKind }, set: { appLibrary.setStore($0) })) {
                ForEach(AppLibrary.StoreKind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if appLibrary.storeKind == .drive { drive }
            if let error = appLibrary.openError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("Keepers Library")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text(appLibrary.storeKind.detail)
                if let warning = appLibrary.storeKind.warning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                Text("Each place has its own library: switching shows the other one.")
            }
        }
        .confirmationDialog(waitingTitle, isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { Task { await appLibrary.signOutOfGoogle() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("They stay on this iPhone, but they won't upload to Google Drive until you sign in again.")
        }
    }

    private var waitingTitle: String {
        let n = appLibrary.originalsWaiting
        return n == 1 ? "1 original hasn't uploaded yet" : "\(n) originals haven't uploaded yet"
    }

    @ViewBuilder private var drive: some View {
        if appLibrary.driveSignedIn {
            LabeledContent("Google", value: "Signed in")
            if let status = appLibrary.driveStatus { LabeledContent("Sync", value: status) }
            Toggle(isOn: $appLibrary.useCellular) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Use Cellular Data")
                    Text("Upload and download originals on cellular too. Off, they wait for Wi-Fi; edits and previews always sync.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Button("Sign Out of Google", role: .destructive) {
                // Originals still uploading: say what happens to them first.
                if appLibrary.originalsWaiting > 0 { confirmSignOut = true } else {
                    Task { await appLibrary.signOutOfGoogle() }
                }
            }
        } else {
            Button(signingIn ? "Signing In…" : "Sign in with Google") {
                signingIn = true
                Task {
                    await appLibrary.signInWithGoogle { url, scheme in
                        try await webAuth.authenticate(using: url, callbackURLScheme: scheme)
                    }
                    signingIn = false
                }
            }
            .disabled(signingIn || appLibrary.driveAuth == nil)
        }
    }
}

/// Developer › library tools: sync now, last sync, clearing downloaded originals, and the
/// Google client ID (built in from Local.xcconfig; pasting one overrides it).
private struct LibraryDeveloperSection: View {
    @ObservedObject var appLibrary: AppLibrary
    @State private var cleared: Int?

    var body: some View {
        Section {
            if let last = appLibrary.lastSync {
                LabeledContent("Last checked", value: last.formatted(date: .omitted, time: .shortened))
            }
            Button("Sync Now") { Task { await appLibrary.sync() } }
            if appLibrary.storeKind == .drive {
                Button("Clear Downloaded Originals") { cleared = appLibrary.clearDownloadedOriginals() }
            }
            TextField("Keepers' iOS client ID", text: $appLibrary.driveClientID)
                .font(.caption.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } header: {
            Text("Developer: Library")
        } footer: {
            if let cleared { Text("Cleared \(cleared). Editing or exporting one gets it from Google Drive again.") }
        }
    }
}
