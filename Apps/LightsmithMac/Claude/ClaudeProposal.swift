import LightsmithKit
import SwiftUI

/// Claude's proposal for the photo open (docs/CLAUDE-MCP-PLAN.md › Propose): sliders and the
/// values Claude would set them to, and why. Shown on the picture while it's open
/// (`MacEditorModel.proposal`), it's applied whole or dismissed whole. The values are set on the
/// edit as it is at each moment, so an Undo or Auto underneath still shows what Apply would make.
struct ClaudeProposal {
    /// What became of a proposal, for Claude (`get_photo`).
    enum Outcome: String, Sendable {
        case open, applied, dismissed
        /// The owner went to another photo, or closed the editor, with it open.
        case photoClosed = "closed"
    }

    let photoKey: String
    let reason: String
    /// One per slider (`ClaudeTools.parseChanges`).
    let changes: [(control: EditControl, value: Double)]
}

enum ClaudeStyle {
    /// Claude's proposal on the picture and in the panel: apart from the app's own green, so it's
    /// never mistaken for the edit.
    static let tint = Color.orange
}

// MARK: In the panel

/// Over the panel's tabs while a proposal is open, as Crop and Remove are (`OverTabsPanel`):
/// Claude's reason, a button switching the picture between the proposal and the edit as it is
/// (or hold Space), every change by section (from → to), then Dismiss (Esc) and Apply (↵).
struct ClaudeProposalPanel: View {
    @ObservedObject var model: MacEditorModel
    let proposal: ClaudeProposal

    var body: some View {
        OverTabsPanel(tint: ClaudeStyle.tint,
                      cancel: .init(label: "Dismiss", help: "Leave your edit as it is (Esc)") { model.dismissProposal() },
                      done: .init(label: "Apply Claude's Changes", help: "Make every change, as one step you can undo (↵)") {
                          model.applyProposal()
                      },
                      prominentDone: true) {
            HStack {
                Label("Claude's Proposal", systemImage: "sparkles").font(.headline)
                Spacer()
            }
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                if !proposal.reason.isEmpty {
                    Text(proposal.reason)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // One click between them; holding Space shows your edit until it's let go.
                Button {
                    model.showingCurrent.toggle()
                } label: {
                    Label(model.showingCurrent ? "Show Claude's Proposal" : "Show Your Edit",
                          systemImage: model.showingCurrent ? "sparkles" : "eye")
                        .frame(maxWidth: .infinity)
                }
                .help("Switch the picture between Claude's changes and your edit as it is (hold Space to see your edit)")
                changes
            }
        }
    }

    /// Each section's changes under its title, in the panel's order.
    private var changes: some View {
        let rows = EditControls.apply(proposal.changes, to: model.settings).changes
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(EditControls.sections, id: \.self) { title in
                let inSection = rows.filter { $0.control.section.title == title }
                if !inSection.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        SectionHeader(title)
                        ForEach(inSection, id: \.name) { row($0) }
                    }
                }
            }
        }
    }

    /// As the slider reads it: Contrast 0 → +25, Exposure +0.00 EV → +0.30 EV.
    private func row(_ c: EditControls.Change) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(c.name)
            Spacer()
            Text("\(c.control.text(c.from)) → \(c.control.text(c.to))")
                .monospacedDigit()
                .foregroundStyle(abs(c.to - c.from) < 1e-9 ? .secondary : .primary)
        }
        .font(.callout)
        .help(c.clamped ? "Claude asked for \(c.control.text(c.asked)); kept to the slider's range" : "")
    }
}

// MARK: On the picture

/// Claude's colour round the picture while it shows the proposal; the label saying whose picture
/// it is sits with the editor's other labels (`EditorCanvas.overlays`).
struct ClaudeProposalMark: View {
    @ObservedObject var model: MacEditorModel

    var body: some View {
        Rectangle()
            .strokeBorder(ClaudeStyle.tint, lineWidth: 3)
            .opacity(model.showsProposal ? 1 : 0)
            .animation(.easeInOut(duration: 0.15), value: model.showsProposal)
            .allowsHitTesting(false)
    }
}
