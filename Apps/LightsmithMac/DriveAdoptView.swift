import AppKit
import AuthenticationServices
import LightsmithKit
import SwiftUI

/// The owner's one-off import of a photo archive already in Google Drive, copied inside Drive
/// with no download or upload, each original then put in Drive's trash (docs/DRIVE-ADOPT-PLAN.md). Hidden unless switched on:
/// `defaults write <bundle id> library.driveAdoptTool -bool YES`.
@MainActor
final class DriveAdoptModel: ObservableObject {
    static let switchKey = "library.driveAdoptTool"
    static var isOn: Bool { UserDefaults.standard.bool(forKey: switchKey) }

    enum Phase {
        case idle
        case scanning(folders: Int)
        case scanned(DriveAdoption.Scan)
        case running(DriveAdoption.Progress)
        case done(DriveAdoption.Report, stopped: Bool)
        case failed(String)
    }

    @Published var phase = Phase.idle
    @Published var folderLink = ""
    @Published private(set) var signedIn = false
    @Published private(set) var reportURL: URL?
    private var auth: DriveAuth?
    private var work: Task<Void, Never>?
    /// The import's own sign-in: full Drive access, kept apart from the library's.
    private let storage = KeychainDriveTokenStorage(account: "adopt-tokens")

    /// The OAuth client the library uses, with the wider scope.
    func prepare(clientID: String) {
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id.hasSuffix(".apps.googleusercontent.com"), auth?.clientID != id else { return }
        auth = DriveAuth(clientID: id, scopes: [DriveAuth.fullDriveScope], storage: storage)
        signedIn = storage.load() != nil
    }

    func signIn(_ authenticate: (URL, String) async throws -> URL) async {
        guard let auth else { phase = .failed("Paste the Google client ID first."); return }
        do {
            let callback = try await authenticate(await auth.signInURL(), auth.callbackScheme)
            try await auth.finishSignIn(callback: callback)
            signedIn = true
            phase = .idle
        } catch {
            phase = .failed("Google sign-in: \(error.localizedDescription)")
        }
    }

    func signOut() async {
        await auth?.signOut()
        signedIn = false
        phase = .idle
    }

    var isWorking: Bool {
        switch phase {
        case .scanning, .running: return true
        default: return false
        }
    }

    /// The folder's ID from a Drive link (".../folders/<id>", "?id=<id>") or the ID itself.
    static func folderID(from link: String) -> String? {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = text.range(of: "/folders/") {
            let id = text[range.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
            return id.isEmpty ? nil : String(id)
        }
        if let id = URLComponents(string: text)?.queryItems?.first(where: { $0.name == "id" })?.value, !id.isEmpty { return id }
        let isID = !text.isEmpty && text.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return isID ? text : nil
    }

    private func adoption(_ session: LibrarySession) -> DriveAdoption? {
        guard let auth, let store = session.openDriveStore, let library = session.library else { return nil }
        let mover = DriveClient(transport: URLSessionDriveTransport(), tokens: auth)
        return DriveAdoption(mover: mover, store: store, device: library.device)
    }

    func scan(_ session: LibrarySession) {
        guard let folder = Self.folderID(from: folderLink) else { phase = .failed("That isn't a Google Drive folder link."); return }
        phase = .scanning(folders: 0)
        reportURL = nil
        work = Task {
            guard let job = adoption(session) else { phase = .failed("Open the library in Google Drive first."); return }
            do {
                // What's kept and which names are taken, as of now (a sync under way is waited for).
                try await session.syncNow()
                let scan = try await job.scan(folder: folder) { count in
                    Task { @MainActor in if case .scanning = self.phase { self.phase = .scanning(folders: count) } }
                }
                phase = .scanned(scan)
            } catch is CancellationError {
                phase = .idle
            } catch {
                phase = .failed(DriveStore.describe(error))
            }
        }
    }

    func run(_ scan: DriveAdoption.Scan, session: LibrarySession) {
        guard let job = adoption(session) else { phase = .failed("Open the library in Google Drive first."); return }
        phase = .running(DriveAdoption.Progress(total: scan.total))
        work = Task {
            // Stopped or not, the report has everything done so far.
            var report: DriveAdoption.Report?
            do {
                report = try await job.run(scan) { progress in
                    Task { @MainActor in if case .running = self.phase { self.phase = .running(progress) } }
                }
            } catch is CancellationError {
                // Stopped before anything was done.
                phase = .done(DriveAdoption.Report(), stopped: true)
            } catch {
                phase = .failed(DriveStore.describe(error))
            }
            // The library takes in what arrived (and writes the snapshot a new device starts from).
            await session.sync()
            if let report {
                reportURL = Self.write(report, scan: scan)
                phase = .done(report, stopped: report.stopped)
            }
        }
    }

    func stop() { work?.cancel() }

    /// A text report beside the library's catalogs, for what was renamed, left out or failed.
    static func write(_ report: DriveAdoption.Report, scan: DriveAdoption.Scan) -> URL? {
        var lines = ["Brought in: \(report.adopted.count)", "Failed: \(report.failed.count)", ""]
        if report.stopped { lines += ["Stopped part way: scan again to finish.", ""] }
        if let check = report.checkFailed { lines += ["Stopped at the check: \(check)", ""] }
        lines += ["Renamed (archive name → library name):"] + report.renamed.map { "  \($0.from) → \($0.to)" } + [""]
        if report.stoppedForSpace { lines += ["Stopped while Drive had room: empty Drive's trash, then scan again.", ""] }
        lines += ["Originals put in Drive's trash: \(ByteCountFormatter.string(fromByteCount: report.inTrash, countStyle: .file))", ""]
        lines += ["Failed (scan again to retry):"] + report.failed.map { "  \($0.name): \($0.reason)" } + [""]
        lines += ["Previews from Drive's thumbnail:"] + report.driveThumbnails.map { "  \($0)" } + [""]
        lines += ["No preview yet (made from the original later):"] + report.noPreview.map { "  \($0)" } + [""]
        lines += ["Already in the library, put in Drive's trash:"] + report.trashedKept.map { "  \($0)" } + [""]
        lines += ["Can't tell yet: the same name and size as a photo still uploading, left in place (scan again later):"]
            + scan.cantTellYet.map { "  \($0.path)" } + [""]
        lines += ["The same name and size as another photo but a different file, brought in under its own name:"]
            + scan.toAdopt.filter(\.sharesNameAndSize).map { "  \($0.path)" } + [""]
        lines += ["Second copies, left in place:"] + scan.duplicates.map { "  \($0.path)" } + [""]
        lines += ["In Originals/ without a photo in the library (deleted since), left in place:"]
            + scan.strays.map { "  \($0.path)" } + [""]
        lines += ["Left out, by type:"] + scan.leftOut.sorted { $0.key < $1.key }.map { "  \($0.key): \($0.value)" }
        let dir = URL.applicationSupportDirectory.appendingPathComponent("Library/Drive Imports", isDirectory: true)
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "-")
        let url = dir.appendingPathComponent("Import \(stamp).txt")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }
}

/// Library settings' section for `DriveAdoptModel`.
struct DriveAdoptSection: View {
    @ObservedObject var session: LibrarySession
    @StateObject private var model = DriveAdoptModel()
    @Environment(\.webAuthenticationSession) private var webAuth

    var body: some View {
        Section {
            if !model.signedIn {
                Text("Copies RAWs already in your Google Drive into the library inside Drive, with no download or upload. Needs a second sign-in with full access to your Drive, used only for this.")
                    .foregroundStyle(.secondary)
                Button("Sign In for the Import…") {
                    Task {
                        await model.signIn { url, scheme in try await webAuth.authenticate(using: url, callbackURLScheme: scheme) }
                    }
                }
                .disabled(session.driveAuth == nil)
            } else {
                TextField("Folder link", text: $model.folderLink, prompt: Text("https://drive.google.com/drive/folders/…"))
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .disabled(model.isWorking)
                phaseView
                HStack {
                    if model.isWorking {
                        Button("Stop") { model.stop() }
                    } else {
                        Button("Scan") { model.scan(session) }
                            .disabled(DriveAdoptModel.folderID(from: model.folderLink) == nil || session.openDriveStore == nil)
                        if case .scanned(let scan) = model.phase, scan.hasWork {
                            Button(scan.total > 0 ? "Bring In \(scan.total) Photos"
                                   : "Put \(scan.alreadyInLibrary.count) Already in the Library in the Trash") {
                                model.run(scan, session: session)
                            }
                        }
                        Spacer()
                        Button("Sign Out of the Import", role: .destructive) { Task { await model.signOut() } }
                    }
                }
            }
        } header: {
            Text("Bring In from Google Drive")
        } footer: {
            Text("Each RAW is copied into Lightsmith Library/Originals and checked; once its photo is in the library, the original goes to Drive's trash, which still counts against your storage until you empty it (Drive empties it itself after 30 days). RAWs already in the library (the same file, by checksum) go to the trash too. JPEGs and other files stay where they are. Stopping is safe: scan again to finish.")
                .foregroundStyle(.secondary)
        }
        .onAppear { model.prepare(clientID: session.driveClientID) }
        .onChange(of: session.driveClientID) { _, id in model.prepare(clientID: id) }
    }

    @ViewBuilder private var phaseView: some View {
        switch model.phase {
        case .idle:
            EmptyView()
        case .scanning(let folders):
            LabeledContent("Scanning", value: "\(folders) folders")
        case .scanned(let scan):
            let byExtension = scan.byExtension
            ForEach(byExtension.keys.sorted(), id: \.self) { ext in
                let value = byExtension[ext]!
                LabeledContent(ext, value: "\(value.count) · \(ByteCountFormatter.string(fromByteCount: value.bytes, countStyle: .file))")
            }
            if !scan.resumable.isEmpty { LabeledContent("Moved by the first trial", value: "\(scan.resumable.count)") }
            let half = scan.toAdopt.filter { $0.copy != nil }.count
            if half > 0 { LabeledContent("Half done last time", value: "\(half)") }
            if !scan.alreadyInLibrary.isEmpty {
                LabeledContent("Already in the library", value: "\(scan.alreadyInLibrary.count) (the same file: to the trash)")
            }
            let lookalikes = scan.toAdopt.filter(\.sharesNameAndSize).count
            if lookalikes > 0 { LabeledContent("Same name and size, different photo", value: "\(lookalikes) (brought in)") }
            if !scan.cantTellYet.isEmpty { LabeledContent("Can't tell yet", value: "\(scan.cantTellYet.count) (a photo with that name is still uploading)") }
            if !scan.duplicates.isEmpty { LabeledContent("Second copies", value: "\(scan.duplicates.count)") }
            if !scan.strays.isEmpty {
                LabeledContent("Originals without a photo", value: "\(scan.strays.count) (deleted since; left in Originals)")
            }
            LabeledContent("Left out", value: scan.leftOut.isEmpty ? "nothing"
                           : scan.leftOut.sorted { $0.value > $1.value }.map { "\($0.value) \($0.key)" }.joined(separator: ", "))
            LabeledContent("Folders", value: "\(scan.folders)")
            if let free = scan.free {
                LabeledContent("Free in Drive", value: ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
                               + (scan.bytes > free ? " (not enough for all: it stops part way, for you to empty the trash)" : ""))
            }
        case .running(let progress):
            ProgressView(value: Double(progress.done + progress.failed), total: Double(max(progress.total, 1))) {
                Text("\(progress.done) of \(progress.total)" + (progress.failed > 0 ? " · \(progress.failed) failed" : ""))
            } currentValueLabel: {
                Text(progress.current ?? " ")
            }
        case .done(let report, let stopped):
            if stopped { Text("Stopped. Scan again to finish the rest.") }
            if let check = report.checkFailed { Text(check).foregroundStyle(.red) }
            Group {
                LabeledContent("Brought in", value: "\(report.adopted.count)")
                LabeledContent("Originals in Drive's trash", value: ByteCountFormatter.string(fromByteCount: report.inTrash, countStyle: .file))
                if report.stoppedForSpace {
                    Text("Stopped while Drive still had room. Empty Drive's trash, then scan again for the rest.")
                }
                if !report.renamed.isEmpty { LabeledContent("Renamed", value: "\(report.renamed.count)") }
                if !report.trashedKept.isEmpty { LabeledContent("Already in the library, to the trash", value: "\(report.trashedKept.count)") }
                if !report.failed.isEmpty {
                    LabeledContent("Failed", value: "\(report.failed.count) (scan again to retry)")
                }
            }
            if let url = model.reportURL {
                Button("Show Report") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        case .failed(let message):
            Text(message).foregroundStyle(.red)
        }
    }
}
