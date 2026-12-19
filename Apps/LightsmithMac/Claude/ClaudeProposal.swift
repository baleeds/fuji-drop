import LightsmithKit
import SwiftUI

/// Claude's proposal for the photo open (docs/CLAUDE-MCP-PLAN.md › Propose, docs/CLAUDE-TOOLS-PLAN.md):
/// changes to the whole frame's sliders, masks' and Portrait's (All's or a person's), and why.
/// Shown on the picture while it's open (`MacEditorModel.proposal`), by cards the owner can leave
/// out (`MacEditorModel.proposalExcluded`); applied as one step, or dismissed. The plan is made on
/// the edit as it is at each moment (`ClaudePlan.apply`), so an Undo or Auto underneath still shows
/// what Apply would make.
struct ClaudeProposal {
    /// What became of a proposal, for Claude (`get_photo`).
    enum Outcome: Equatable, Sendable {
        case open, applied, dismissed
        /// Applied without some cards: their names ("Sky", "Person 3").
        case partlyApplied(leftOut: [String])
        /// The owner went to another photo, or closed the editor, with it open.
        case photoClosed

        var name: String {
            switch self {
            case .open: return "open"
            case .applied: return "applied"
            case .dismissed: return "dismissed"
            case .partlyApplied: return "partly applied"
            case .photoClosed: return "closed"
            }
        }
    }

    let photoKey: String
    let reason: String
    let plan: ClaudePlan
}

enum ClaudeStyle {
    /// Claude's proposal on the picture and in the panel: apart from the app's own green, so it's
    /// never mistaken for the edit.
    static let tint = Color.orange
}

// MARK: In the panel

/// Over the panel's tabs while a proposal is open, as Crop and Remove are (`OverTabsPanel`):
/// Claude's reason, a line saying how big it is, a button switching the picture between the
/// proposal and the edit as it is (or hold Space), then a card per section, mask and person
/// (Whole Picture, Masks, People), each with a checkbox; then Dismiss (Esc) and Apply (↵).
/// The look is a first pass: docs/mockups/claude-proposal.html is the design to refine it to
/// (faces' squares on people's cards, hover marks on the picture, folding).
struct ClaudeProposalPanel: View {
    @ObservedObject var model: MacEditorModel
    let proposal: ClaudeProposal

    var body: some View {
        let rows = proposal.plan.rows(on: model.settings, excluding: model.proposalExcluded)
        let cards = proposal.plan.cards.filter { c in rows.contains { $0.card == c } }
        let taken = rows.filter { !model.proposalExcluded.contains($0.card) }.count
        OverTabsPanel(tint: ClaudeStyle.tint,
                      cancel: .init(label: "Dismiss", help: "Leave your edit as it is (Esc)") { model.dismissProposal() },
                      done: .init(label: applyLabel(taken: taken, of: rows.count),
                                  help: "Make the checked changes, as one step you can undo (↵)") {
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
                Text(summary(rows: rows, cards: cards))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                // One click between them; holding Space shows your edit until it's let go.
                Button {
                    model.showingCurrent.toggle()
                } label: {
                    Label(model.showingCurrent ? "Show Claude's Proposal" : "Show Your Edit",
                          systemImage: model.showingCurrent ? "sparkles" : "eye")
                        .frame(maxWidth: .infinity)
                }
                .help("Switch the picture between Claude's changes and your edit as it is (hold Space to see your edit)")
                ForEach(ProposalCard.Group.allCases, id: \.self) { group in
                    let inGroup = cards.filter { $0.group == group }
                    if !inGroup.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            SectionHeader(group.title)
                            ForEach(inGroup, id: \.self) { card in
                                cardView(card, rows: rows.filter { $0.card == card })
                            }
                        }
                    }
                }
            }
        }
    }

    private func applyLabel(taken: Int, of total: Int) -> String {
        if taken == total { return "Apply Claude's Changes" }
        if taken == 0 { return "Nothing to Apply" }
        return "Apply \(taken) of \(total) Changes"
    }

    /// "4 sliders · 2 masks · 3 people".
    private func summary(rows: [ClaudePlan.Row], cards: [ProposalCard]) -> String {
        let sliders = rows.filter { $0.card.group == .whole }.count
        let masks = cards.filter { $0.group == .masks }.count
        let people = cards.filter { if case .person = $0 { return true }; return false }.count
        let all = cards.contains(.portraitAll)
        var parts: [String] = []
        if sliders > 0 { parts.append(sliders == 1 ? "1 slider" : "\(sliders) sliders") }
        if masks > 0 { parts.append(masks == 1 ? "1 mask" : "\(masks) masks") }
        if people > 0 { parts.append(people == 1 ? "1 person" : "\(people) people") }
        if all { parts.append("All") }
        return parts.joined(separator: " · ")
    }

    /// A card: its checkbox and title (a mask Apply adds says New), then its rows; left out, dimmed.
    private func cardView(_ card: ProposalCard, rows: [ClaudePlan.Row]) -> some View {
        let on = !model.proposalExcluded.contains(card)
        return VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { on }, set: { model.setProposalCard(card, included: $0) })) {
                HStack(spacing: 6) {
                    Text(card.title(in: model.settings)).font(.callout.weight(.semibold))
                    if rows.contains(where: \.addsMask) {
                        Text("New")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 4)
                            .background(RoundedRectangle(cornerRadius: 3).fill(ClaudeStyle.tint))
                            .foregroundStyle(.black)
                    }
                }
            }
            .toggleStyle(.checkbox)
            .help(on ? "Leave these changes out" : "Put these changes back")
            VStack(alignment: .leading, spacing: 2) {
                ForEach(rows.indices, id: \.self) { row(rows[$0]) }
            }
            .padding(.leading, 20)
            .opacity(on ? 1 : 0.45)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
    }

    /// As the slider reads it: Contrast 0 → +25, Exposure +0.00 EV → +0.30 EV; a person's own
    /// value tagged; one the plan set back to All's, "follows All".
    private func row(_ r: ClaudePlan.Row) -> some View {
        let c = r.change
        return HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(c.name)
            if r.isOwn {
                Text("own")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(ClaudeStyle.tint)
                    .help("This person's own value: All's doesn't move it")
            }
            Spacer()
            if r.followsAll {
                Text("\(c.control.text(c.from)) → follows All")
                    .foregroundStyle(.secondary)
                    .help("Claude's value is All's, so this person follows All again")
            } else {
                Text("\(c.control.text(c.from)) → \(c.control.text(c.to))")
                    .monospacedDigit()
            }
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
