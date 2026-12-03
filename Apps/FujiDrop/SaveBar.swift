import FujiDropKit
import SwiftUI
import UIKit

/// A compact bar at the bottom of every screen while picks save to Photos: progress, the
/// photo being saved, and stop. When done it offers to open Photos (and hides itself after
/// a few seconds), or lists failures with Retry. Drawn above the reconnect overlay, so it
/// says when saving is waiting for the camera.
struct SaveBar: View {
    @ObservedObject var saves: KeepQueue
    let waitingForCamera: Bool
    @Environment(\.openURL) private var openURL
    /// When the photo being saved started, and how long the run's photos have taken: the bar
    /// fills steadily through each photo instead of jumping only when one finishes.
    @State private var photoStarted = Date()
    @State private var runStarted = Date()
    /// Keeping into the Keepers library rather than saving to Photos.
    private var toLibrary: Bool { AppLibrary.isEnabled }

    var body: some View {
        if let p = saves.progress {
            BottomBar(title: title(p)) {
                thumbnail(p)
            } detail: {
                detail(p)
            } actions: {
                actions(p)
            }
            .animation(.default, value: p)
            .onChange(of: p.done) { old, new in
                if new < old || new == 0 { runStarted = Date() }
                photoStarted = Date()
            }
            .onAppear {
                runStarted = Date()
                photoStarted = Date()
            }
            // A clean run hides itself; failures stay until dismissed or retried.
            .task(id: p.phase) {
                guard p.phase == .done else { return }
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { saves.dismiss() }
            }
        }
    }

    @ViewBuilder private func thumbnail(_ p: KeepQueue.Progress) -> some View {
        if let image = p.current {
            Image(uiImage: UIImage(cgImage: image)).resizable().scaledToFill()
        } else {
            let (symbol, color) = icon(p.phase)
            Image(systemName: symbol).font(.title3).foregroundStyle(color)
        }
    }

    private func title(_ p: KeepQueue.Progress) -> String {
        switch p.phase {
        case .saving: return "\(toLibrary ? "Keeping" : "Saving") \(p.position) of \(p.total)"
        case .done:
            if toLibrary { return p.savedCount == 1 ? "Kept" : "Kept \(p.savedCount)" }
            return p.savedCount == 1 ? "Saved to Photos" : "Saved \(p.savedCount) to Photos"
        case .partial: return "\(toLibrary ? "Kept" : "Saved") \(p.savedCount) · \(p.failures.count) failed"
        case .stopped: return "Stopped · \(toLibrary ? "kept" : "saved") \(p.savedCount) of \(p.total)"
        case .blocked: return "Allow Photos access to save"
        }
    }

    @ViewBuilder private func detail(_ p: KeepQueue.Progress) -> some View {
        switch p.phase {
        case .saving:
            // Through the current photo by time: the run's average so far (4 s to start, a
            // keep's usual time on the phone), never past 90 % of it until it's really done.
            TimelineView(.animation(minimumInterval: 0.1)) { context in
                let average = p.done > 0 ? max(1, photoStarted.timeIntervalSince(runStarted) / Double(p.done)) : 4
                let part = min(context.date.timeIntervalSince(photoStarted) / average, 0.9)
                ProgressView(value: min(Double(p.done) + part, Double(p.total)), total: Double(max(p.total, 1)))
            }
            if waitingForCamera {
                Text("Paused until the camera is back").font(.caption).foregroundStyle(.secondary)
            }
        case .partial:
            Text(p.failures.map { "\($0.id): \($0.reason)" }.joined(separator: "\n"))
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
        case .blocked:
            Text("Keepers needs permission to add photos.").font(.caption).foregroundStyle(.secondary)
        case .done, .stopped:
            EmptyView()
        }
    }

    @ViewBuilder private func actions(_ p: KeepQueue.Progress) -> some View {
        switch p.phase {
        case .saving:
            Button("Stop", systemImage: "stop.fill", action: saves.cancel).labelStyle(.iconOnly)
        case .done:
            if !toLibrary {
                Button("Open") { openURL(URL(string: "photos-redirect://")!) }.buttonStyle(.bordered)
            }
            closeButton
        case .partial:
            Button("Retry", action: saves.retryFailed).buttonStyle(.bordered)
            closeButton
        case .stopped:
            closeButton
        case .blocked:
            Button("Settings") { openURL.settings() }
                .buttonStyle(.bordered)
            Button("Try Again", action: saves.resume).buttonStyle(.bordered)
        }
    }

    private var closeButton: some View {
        Button("Close", systemImage: "xmark", action: saves.dismiss).labelStyle(.iconOnly)
    }

    private func icon(_ phase: KeepQueue.Progress.Phase) -> (String, Color) {
        switch phase {
        case .saving: return ("square.and.arrow.down", .secondary)
        case .done: return ("checkmark.circle.fill", .green)
        case .partial, .blocked: return ("exclamationmark.triangle.fill", .orange)
        case .stopped: return ("stop.circle", .secondary)
        }
    }
}

/// The bar at the bottom of every screen while work runs in the background (saving, keeping,
/// exporting): a 40 pt thumbnail, a title over its detail, and actions on the right.
struct BottomBar<Thumbnail: View, Detail: View, Actions: View>: View {
    let title: String
    @ViewBuilder let thumbnail: () -> Thumbnail
    @ViewBuilder let detail: () -> Detail
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 12) {
            thumbnail()
                .frame(width: 40, height: 40)
                .background(Color(white: 0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold))
                detail()
            }
            Spacer(minLength: 0)
            actions()
        }
        .padding(10)
        // Glass, like the photo's action bar: right over the black viewer and the light feeds.
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18))
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}
