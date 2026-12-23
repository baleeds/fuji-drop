import AuthenticationServices
import LightsmithKit
import SwiftUI

/// Phase 0's window: where the library lives, signing in, and what the last sync found.
struct LibraryStatusView: View {
    @ObservedObject var session: LibrarySession
    @Environment(\.webAuthenticationSession) private var webAuth
    @State private var libraryPhotos: Int?
    @State private var signingIn = false
    @State private var folderError: String?

    var body: some View {
        Form {
            Section("Library") {
                if session.isEnabled {
                    LabeledContent("Where", value: session.storeKind.title)
                    if session.storeKind == .local, let path = MacLibraryHost.shared.folderPath {
                        LabeledContent("Folder", value: path)
                    }
                } else {
                    Text("Choose where the Lightsmith Library lives. Pick the same Google Drive account as your iPhone to share its photos.")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Use a Folder…", action: chooseFolder)
                    Button(session.driveSignedIn ? "Use Google Drive" : "Sign In to Google Drive…", action: chooseDrive)
                        .disabled(signingIn || session.driveAuth == nil)
                }
                if let folderError { Text(folderError).foregroundStyle(.red) }
                // Before a library is chosen, a failed sign-in shows here (the Sync section isn't up).
                if !session.isEnabled, let error = session.openError { Text(error).foregroundStyle(.red) }
            }
            Section {
                TextField("Client ID", text: $session.driveClientID, prompt: Text("….apps.googleusercontent.com"))
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
            } header: {
                Text("Google client ID")
            } footer: {
                Text(session.driveAuth == nil
                     ? "Paste the client ID from the iPhone (Settings › Developer: Library) to sign in to Google Drive."
                     : "Signing in uses this OAuth client.")
                    .foregroundStyle(.secondary)
            }
            if session.isEnabled {
                Section("Sync") {
                    LabeledContent("Photos", value: libraryPhotos.map { "\($0)" } ?? "—")
                    if session.firstSyncPending { LabeledContent("Status", value: "Getting your library…") }
                    if let status = session.driveStatus { LabeledContent("Google Drive", value: status) }
                    if let last = session.lastSync {
                        LabeledContent("Last sync", value: last.formatted(date: .omitted, time: .standard))
                    }
                    if session.originalsWaiting > 0 { LabeledContent("Originals waiting", value: "\(session.originalsWaiting)") }
                    if let problem = session.storeProblem { Text(describe(problem)).foregroundStyle(.orange) }
                    if let error = session.openError { Text(error).foregroundStyle(.red) }
                    HStack {
                        Button("Sync Now") { Task { await session.sync() } }
                        if session.driveSignedIn {
                            Button("Sign Out of Google", role: .destructive) { Task { await session.signOutOfGoogle() } }
                        }
                    }
                }
            }
            if DriveAdoptModel.isOn, session.isEnabled, session.storeKind == .drive, session.driveSignedIn {
                DriveAdoptSection(session: session)
            }
        }
        .formStyle(.grouped)
        .task(id: session.revision) { libraryPhotos = await session.library?.count }
    }

    private func chooseFolder() {
        guard let url = MacLibraryHost.shared.pickFolder() else { return }
        do {
            try MacLibraryHost.shared.setFolder(url)
            folderError = nil
            if session.isEnabled, session.storeKind == .local {
                session.reopenLocal()
            } else if session.isEnabled {
                session.setStore(.local)
            } else {
                session.choose(.local)
            }
        } catch {
            folderError = "Couldn't use that folder: \(error.localizedDescription)"
        }
    }

    private func chooseDrive() {
        guard !session.driveSignedIn else { useDrive(); return }
        signingIn = true
        Task {
            await session.signInWithGoogle { url, scheme in
                try await webAuth.authenticate(using: url, callbackURLScheme: scheme)
            }
            if session.driveSignedIn { useDrive() }
            signingIn = false
        }
    }

    private func useDrive() {
        if session.isEnabled { session.setStore(.drive) } else { session.choose(.drive) }
    }

    private func describe(_ problem: LibrarySession.StoreProblem) -> String {
        switch problem {
        case .signedOut: return "Signed out of Google: sign in again to sync."
        case .full: return "Google Drive is full: originals wait on this Mac."
        case .unavailable(let reason): return "Can't reach the library: \(reason)"
        }
    }
}
