import SwiftUI
import UIKit

/// The bar at the bottom of the screen for a job (`Activity`): keeping picks, exporting, a
/// paste, a preset, Apply Auto, a copy. A 40 pt picture or icon, the title over its progress and
/// detail, and the job's buttons. Once the job is done it goes by itself (`Activity.hidesAfter`),
/// unless it needs attention. Jobs at once stack, each in its own bar.
struct ActivityBar: View {
    let activity: Activity?

    var body: some View {
        if let activity {
            bar(activity)
                .animation(.default, value: activity)
                .task(id: activity) {
                    guard let after = activity.hidesAfter, let close = activity.close else { return }
                    try? await Task.sleep(for: after)
                    if !Task.isCancelled { close.perform() }
                }
        }
    }

    private func bar(_ a: Activity) -> some View {
        HStack(spacing: 12) {
            thumbnail(a)
                .frame(width: 40, height: 40)
                // Follows the glass's light or dark look, so the icon reads on either.
                .background(.fill.tertiary)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(a.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                if let progress = a.progress { ProgressBar(progress: progress) }
                if let detail = a.detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                if let summary = a.failureSummary { Text(summary).font(.caption).foregroundStyle(.orange) }
                if !a.failures.isEmpty {
                    Text(a.failures.joined(separator: "\n")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityHint(a.hint ?? "")
            Spacer(minLength: 0)
            ForEach(Array(a.actions.enumerated()), id: \.offset) { _, action in button(action) }
        }
        .padding(10)
        // Glass, like the photo's action bar: right over the black viewer and the light feeds.
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18))
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    @ViewBuilder private func thumbnail(_ a: Activity) -> some View {
        if let image = a.thumbnail, a.outcome == .running {
            Image(uiImage: UIImage(cgImage: image)).resizable().scaledToFill()
        } else if a.outcome == .running, a.progress == nil {
            ProgressView()
        } else {
            Image(systemName: a.symbol).font(.title3).foregroundStyle(color(a.tone))
        }
    }

    @ViewBuilder private func button(_ action: Activity.Action) -> some View {
        switch action.role {
        case .stop:
            Button(action.title, systemImage: "stop.fill", action: action.perform).labelStyle(.iconOnly)
        case .close:
            Button(action.title, systemImage: "xmark", action: action.perform).labelStyle(.iconOnly)
        case .plain:
            Button(action.title, action: action.perform).buttonStyle(.bordered)
        }
    }

    private func color(_ tone: Activity.Tone) -> Color {
        switch tone {
        case .neutral: return .secondary
        case .success: return .green
        case .warning: return .orange
        }
    }
}

/// Done of total; paced, it fills through the item under way by time.
private struct ProgressBar: View {
    let progress: Activity.Progress

    var body: some View {
        let total = Double(max(progress.total, 1))
        if let paced = progress.paced {
            TimelineView(.animation(minimumInterval: 0.1)) { context in
                let part = min(context.date.timeIntervalSince(paced.started) / paced.seconds, 0.9)
                ProgressView(value: min(Double(progress.done) + part, total), total: total)
            }
        } else {
            ProgressView(value: Double(progress.done), total: total)
        }
    }
}
