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
    /// Each proposal its own: the panel starts afresh with a new one (`.id`).
    let id = UUID()
}

enum ClaudeStyle {
    /// Claude's proposal on the picture and in the panel: apart from the app's own green, so it's
    /// never mistaken for the edit.
    static let tint = Color.orange
}

// MARK: In the panel

/// Over the panel's tabs while a proposal is open, as Crop and Remove are (`OverTabsPanel`):
/// Claude's reason, a line saying how big it is, a button switching the picture between the
/// proposal and the edit as it is (or hold Space), then the cards by group (Whole Picture, Masks,
/// People), each with a checkbox, its icon (a person's: their face, as the picture shows it), and
/// its rows; then Dismiss (Esc) and Apply (↵). docs/mockups/claude-proposal.html is the design.
struct ClaudeProposalPanel: View {
    @ObservedObject var model: MacEditorModel
    let proposal: ClaudeProposal
    /// Cards the owner folded (true) or unfolded (false); the rest as `openRows` says.
    @State private var folded: [ProposalCard: Bool] = [:]

    /// Up to `openRows` rows, every card open; past that, the first of each group.
    private static let openRows = 8

    var body: some View {
        let rows = proposal.plan.rows(on: model.settings, excluding: model.proposalExcluded)
        let byCard = Dictionary(grouping: rows, by: \.card)
        let cards = proposal.plan.cards.filter { byCard[$0] != nil }
        let taken = rows.filter { !model.proposalExcluded.contains($0.card) }.count
        let faces = cards.contains { $0.group == .people } ? model.shownFaces : []
        OverTabsPanel(tint: ClaudeStyle.tint,
                      cancel: .init(label: "Dismiss", help: "Leave your edit as it is (Esc)") { model.dismissProposal() },
                      done: .init(label: applyLabel(taken: taken, of: rows.count),
                                  help: "Make the checked changes, as one step you can undo (↵)") {
                          model.applyProposal()
                      },
                      prominentDone: true) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles").foregroundStyle(ClaudeStyle.tint)
                Text("Claude's Proposal").font(.headline)
                Spacer()
            }
        } content: {
            VStack(alignment: .leading, spacing: 10) {
                if !proposal.reason.isEmpty {
                    Text(proposal.reason)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                summary(rows: rows, cards: cards)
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
                                let isFolded = folded[card] ?? (rows.count > Self.openRows && card != inGroup.first)
                                ProposalCardView(card: card, title: card.title(in: model.settings), symbol: symbol(card),
                                                 rows: byCard[card] ?? [], picture: model.picture, faces: squares(card, faces),
                                                 included: !model.proposalExcluded.contains(card),
                                                 include: { model.setProposalCard(card, included: $0) },
                                                 folded: isFolded) { folded[card] = !isFolded }
                            }
                        }
                    }
                }
            }
        }
    }

    /// A person's face square, All's first four; none for the rest.
    private func squares(_ card: ProposalCard, _ faces: [PortraitFace]) -> [CGRect] {
        switch card {
        case .person(let n, _): return faces.first { $0.number == n }.map { [$0.square] } ?? []
        case .portraitAll: return faces.prefix(4).map(\.square)
        default: return []
        }
    }

    /// The card's symbol where it shows no faces: its section's, its mask's, the stock's or crop's.
    private func symbol(_ card: ProposalCard) -> String {
        switch card {
        case .stock: return EditTool.stock.systemImage
        case .crop: return EditTool.crop.systemImage
        case .layer(let id): return model.settings.layerIndex(id: id).map { model.settings.layers[$0].region.systemImage } ?? EditTool.masks.systemImage
        case .region(let r): return r.systemImage
        case .section(let g): return g.systemImage
        case .portraitAll, .person: return EditTool.portrait.systemImage
        }
    }

    private func applyLabel(taken: Int, of total: Int) -> String {
        if taken == total { return "Apply Claude's Changes" }
        if taken == 0 { return "Nothing to Apply" }
        return "Apply \(taken) of \(total) Changes"
    }

    /// "Film Stock · Crop · 4 sliders · 2 masks · 3 people", each part a small chip.
    private func summary(rows: [ClaudePlan.Row], cards: [ProposalCard]) -> some View {
        func count(_ n: Int, _ one: String, _ many: String) -> String? { n == 0 ? nil : n == 1 ? "1 \(one)" : "\(n) \(many)" }
        let parts = [cards.contains(.stock) ? "Film Stock" : nil, cards.contains(.crop) ? "Crop" : nil,
                     count(rows.filter { $0.card.group == .whole && $0.change != nil && !$0.withStock }.count, "slider", "sliders"),
                     count(cards.filter { $0.group == .masks }.count, "mask", "masks"),
                     count(cards.filter { $0.group == .people }.count, "person", "people")].compactMap { $0 }
        return HStack(spacing: 4) {
            ForEach(parts, id: \.self) { part in
                Text(part)
                    .font(.caption)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
            }
        }
    }
}

/// One card: its fold, checkbox, icon and title (a mask Apply adds says New), then its rows; left
/// out, dimmed. A person's icon is their face cropped from the picture, numbered as Claude named
/// them; All's, up to four faces tiled.
private struct ProposalCardView: View {
    let card: ProposalCard
    let title: String
    let symbol: String
    let rows: [ClaudePlan.Row]
    let picture: MacEditorPicture
    /// The faces' squares in the picture shown: a person's, or All's; none for other cards.
    let faces: [CGRect]
    let included: Bool
    let include: (Bool) -> Void
    /// Folded: its rows hidden, how many there are said instead.
    let folded: Bool
    let fold: () -> Void

    var body: some View {
        let dim = included ? 1.0 : 0.45
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button(action: fold) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(folded ? 0 : 90))
                        .frame(width: 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(folded ? "Show these changes" : "Hide these changes")
                Toggle("", isOn: Binding(get: { included }, set: include))
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .tint(ClaudeStyle.tint)
                    .help(included ? "Leave these changes out" : "Put these changes back")
                Group {
                    icon
                    Text(title).font(.callout.weight(.semibold))
                    if rows.contains(where: \.addsMask) { Text("New").claudeTag(filled: true) }
                }
                .opacity(dim)
                Spacer(minLength: 0)
                if folded {
                    Text(rows.count == 1 ? "1 change" : "\(rows.count) changes")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if !folded {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 3) {
                    ForEach(rows.indices, id: \.self) { row(rows[$0]) }
                }
                .padding(.leading, 44)
                .opacity(dim)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
        .animation(.easeInOut(duration: 0.15), value: folded)
    }

    /// The face or faces (a person's, All's), or the symbol.
    @ViewBuilder private var icon: some View {
        switch card {
        case .person(let n, _): ProposalFaces(picture: picture, squares: faces, number: n)
        case .portraitAll: ProposalFaces(picture: picture, squares: faces, number: nil)
        default:
            Image(systemName: symbol)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))
        }
    }

    /// Name (a person's own value tagged), then from → to as the slider reads it. Secondary: what
    /// the stock moved, and a value the plan set back to All's ("follows All"). Kept to the
    /// slider's range: dotted. The stock and the crop in words.
    @ViewBuilder private func row(_ r: ClaudePlan.Row) -> some View {
        switch r.value {
        case .choice(let from, let to):
            GridRow {
                (Text(from).foregroundStyle(.secondary) + Text("  →  ") + Text(to))
                    .fixedSize(horizontal: false, vertical: true)
                    .gridCellColumns(3)
            }
            .font(.callout)
        case .slider(let c):
            GridRow {
                HStack(spacing: 4) {
                    Text(c.name)
                    if r.isOwn {
                        Text("own").claudeTag(filled: false).help("This person's own value: All's doesn't move it")
                    }
                }
                Text(c.control.text(c.from))
                    .foregroundStyle(.secondary)
                    .gridColumnAlignment(.trailing)
                Text(r.followsAll ? "→ follows All" : "→ \(c.control.text(c.to))")
                    .underline(c.clamped && !r.followsAll, pattern: .dot)
                    .foregroundStyle(r.followsAll || r.withStock ? .secondary : .primary)
                    .help(help(r, c))
                    .gridColumnAlignment(.trailing)
            }
            .font(.callout)
            .monospacedDigit()
        }
    }

    /// What a slider row's value means, when it isn't plain.
    private func help(_ r: ClaudePlan.Row, _ c: EditControls.Change) -> String {
        if r.followsAll { return "Claude's value is All's, so this person follows All again" }
        if c.clamped { return "Claude asked for \(c.control.text(c.asked)); kept to the slider's range" }
        if r.withStock { return "The film stock's own, as choosing it in the Stock tab sets it" }
        return ""
    }
}

private extension Text {
    /// Claude's small tags: New (filled), own (outlined).
    func claudeTag(filled: Bool) -> some View {
        font(.caption2.weight(.semibold))
            .foregroundStyle(filled ? Color.black : ClaudeStyle.tint)
            .padding(.horizontal, 4)
            .background(RoundedRectangle(cornerRadius: 3).fill(filled ? ClaudeStyle.tint : .clear))
            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(filled ? .clear : ClaudeStyle.tint, lineWidth: 1))
    }
}

/// Faces cropped from the picture as it shows (the proposal, or the edit while comparing), as
/// Portrait's strip shows them (`FaceTiles`): one, with its number, or up to four tiled. Cropped
/// again when the picture or the squares change.
private struct ProposalFaces: View {
    @ObservedObject var picture: MacEditorPicture
    let squares: [CGRect]
    let number: Int?
    private let side: CGFloat = 28
    @State private var crops: [CGImage?] = []

    var body: some View {
        FaceTiles(crops: crops, side: side)
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.white.opacity(0.15)))
            .overlay(alignment: .bottomTrailing) {
                if let number {
                    Text("\(number)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 2)
                        .background(RoundedRectangle(cornerRadius: 3).fill(Color.black.opacity(0.7)))
                        .padding(1)
                }
            }
            .onChange(of: Key(picture: picture.preview.map(ObjectIdentifier.init), squares: squares), initial: true) {
                guard let preview = picture.preview else { return }
                crops = squares.map { PortraitStrip.crop(preview, $0) }
            }
    }

    private struct Key: Equatable {
        let picture: ObjectIdentifier?
        let squares: [CGRect]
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
