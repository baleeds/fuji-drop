import AuthenticationServices
import LightsmithKit
import SwiftUI

/// A new install's first screens: a welcome (the mark, the name, what Lightsmith does), then
/// where the Lightsmith Library lives. Shown in place of the app until that's chosen.
struct OnboardingView: View {
    @ObservedObject var appLibrary: AppLibrary
    @State private var choosing = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Spacer()
                LightsmithIntro()
                Spacer()
                Button {
                    choosing = true
                } label: {
                    Text("Get Started").font(.headline).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
            .navigationDestination(isPresented: $choosing) {
                LibraryChoiceView(appLibrary: appLibrary)
            }
        }
    }
}

/// The first-run choice of where the Lightsmith Library lives: Google Drive (after signing in)
/// or this iPhone (with its warning). Shown until a choice is made; Settings can change it.
struct LibraryChoiceView: View {
    @ObservedObject var appLibrary: AppLibrary
    @Environment(\.webAuthenticationSession) private var webAuth
    @State private var signingIn = false
    @State private var confirmLocal = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Where should Lightsmith keep your photos?")
                        .font(.largeTitle.weight(.bold))
                    Text("The photos you keep go into the Lightsmith Library: the RAW originals and your edits. You can change this later in Settings.")
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 8)

                option(.drive, symbol: "externaldrive.badge.icloud") {
                    Button {
                        signIn()
                    } label: {
                        Text(signingIn ? "Signing In…" : "Use Google Drive").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(signingIn || appLibrary.driveAuth == nil)
                }

                option(.local, symbol: "iphone") {
                    Button {
                        confirmLocal = true
                    } label: {
                        Text("Keep on This iPhone").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }

                if let error = appLibrary.openError, !signingIn {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 32)
        }
        .controlSize(.large)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Keep Photos Only on This iPhone?", isPresented: $confirmLocal, titleVisibility: .visible) {
            Button("Keep on This iPhone") { appLibrary.choose(.local) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(AppLibrary.StoreKind.local.warning ?? "")
        }
    }

    private func option(_ kind: AppLibrary.StoreKind, symbol: String,
                        @ViewBuilder action: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(kind.title, systemImage: symbol).font(.headline)
            Text(kind.detail).font(.subheadline).foregroundStyle(.secondary)
            if let warning = kind.warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
            }
            action().padding(.top, 4)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func signIn() {
        signingIn = true
        Task {
            await appLibrary.signInWithGoogle { url, scheme in
                try await webAuth.authenticate(using: url, callbackURLScheme: scheme)
            }
            if appLibrary.driveSignedIn { appLibrary.choose(.drive) }
            signingIn = false
        }
    }
}
