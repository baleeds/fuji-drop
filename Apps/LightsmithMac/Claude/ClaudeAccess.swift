import AppKit
import Combine
import Foundation
import SwiftUI

/// Which photos Claude may see, and what it has seen (docs/CLAUDE-MCP-PLAN.md › Privacy). Every
/// tool asks here before it reads the photo open: with "Ask for each photo" (the default) the
/// first read of a photo puts a question over the editor, and Claude waits for the owner's
/// answer. An answer lasts until Lightsmith quits or Claude is turned off; nothing about which
/// photos were allowed is written down. What Claude read is kept in a log on this Mac (Settings ›
/// Claude) and shown for a moment in the editor as it happens.
@MainActor
final class ClaudeAccess: ObservableObject {
    enum Policy: String, CaseIterable, Identifiable {
        case ask, always
        var id: String { rawValue }
        var label: String { self == .ask ? "Ask for each photo" : "Don't ask" }
    }

    /// What became of one read.
    enum Decision: Sendable {
        case allowed, refused
        /// Asked, and the owner hasn't answered yet: the question stays up, and a read after they
        /// allow it goes through.
        case unanswered
        /// Asked, and the editor went to another photo before an answer.
        case moved
    }

    /// One read by Claude, for the log.
    struct Entry: Codable, Identifiable, Sendable {
        enum Outcome: String, Codable, Sendable { case shared, refused, unanswered }
        var id = UUID()
        let date: Date
        /// The photo's library key, to show this photo's reads in the editor.
        let key: String
        let photo: String
        let what: String
        let outcome: Outcome
    }

    /// The question over the editor: Claude is waiting to see this photo.
    struct Request: Identifiable, Equatable {
        let id = UUID()
        let key: String
        let name: String
    }

    @Published var policy: Policy {
        didSet { UserDefaults.standard.set(policy.rawValue, forKey: Self.policyKey) }
    }
    /// The owner's answer for each photo, by library key, until Lightsmith quits: apart from the
    /// policy, which says whether to ask at all. A refused photo's reads fail at once, with no
    /// question, until they allow it.
    @Published private(set) var answers: [String: Answer] = [:]
    enum Answer { case allowed, refused }
    @Published private(set) var request: Request?
    /// Newest first: kept in Lightsmith's own preferences, which only it can read in the sandbox.
    /// Read from there the first time it's wanted (Settings, the badge's popover, a read), not at
    /// launch; written a moment after each read, and as Lightsmith quits.
    var log: [Entry] {
        if let savedLog { return savedLog }
        let loaded = UserDefaults.standard.data(forKey: Self.logKey).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        savedLog = loaded
        return loaded
    }
    /// `log` once read; changed only with `objectWillChange` sent first.
    private var savedLog: [Entry]?
    /// The read just made, shown for a moment in the editor's Claude badge.
    @Published private(set) var flash: Entry?
    /// Claude's last read of each photo since Lightsmith opened, shared or not, by library key:
    /// kept in memory, apart from the log, so clearing the log doesn't take a badge away.
    @Published private(set) var lastRead: [String: Entry] = [:]

    static let policyKey = "claude.access.policy"
    static let logKey = "claude.activity"
    static let logLimit = 300
    /// How long a read waits for the owner's answer. Claude's apps give up on a tool after about a
    /// minute; the question stays up past this, so a read after the owner answers goes through.
    static let answerTime = Duration.seconds(45)

    private var waiting: [UUID: CheckedContinuation<Decision, Never>] = [:]
    private var attention: Int?
    private var photoWatch: AnyCancellable?
    private var saveTask: Task<Void, Never>?
    private var quitWatch: NSObjectProtocol?

    init(editor: MacEditorModel) {
        policy = UserDefaults.standard.string(forKey: Self.policyKey).flatMap(Policy.init) ?? .ask
        // Another photo in the editor: the question for the one before goes, unanswered.
        photoWatch = editor.$photo.sink { [weak self] photo in
            MainActor.assumeIsolated {
                guard let self, let photo, let request = self.request, request.key != photo.key else { return }
                self.request = nil
                self.resumeAll(.moved)
            }
        }
        quitWatch = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                                           queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveLog() }
        }
    }

    /// What the editor's badge says for a photo; nil, no badge. Every badge rule is here.
    enum Badge {
        case viewed(Entry), canSee, cannotSee, asked
    }

    /// No badge until Claude has come to the photo since Lightsmith opened (read it, asked for it)
    /// or the owner has answered for it; a refused photo keeps its badge, the way to let Claude
    /// see it. Then what Claude last read, if it was shared.
    func badge(for key: String) -> Badge? {
        let answer = answers[key], last = lastRead[key]
        if answer == .refused { return .cannotSee }
        if let last, last.outcome == .shared { return .viewed(last) }
        // Allowed after a read that wasn't (answered late, or from the badge).
        if answer == .allowed || (policy == .always && last != nil) { return .canSee }
        return last != nil ? .asked : nil
    }

    /// Asked by a tool before it reads `photo`: allowed, refused, or (asking) the owner's answer.
    /// `what` is what the tool reads, for the log ("Whole picture, 1024 px").
    func permit(key: String, photo: String, what: String) async -> Decision {
        let decision: Decision
        switch (policy, answers[key]) {
        case (.always, _), (_, .allowed): decision = .allowed
        case (_, .refused): decision = .refused
        case (.ask, nil): decision = await ask(key: key, name: photo)
        }
        note(key: key, photo: photo, what: what, decision)
        return decision
    }

    private func ask(key: String, name: String) async -> Decision {
        if request?.key != key {
            if request != nil { resumeAll(.moved) }
            request = Request(key: key, name: name)
            if !NSApp.isActive { attention = NSApp.requestUserAttention(.informationalRequest) }
        }
        let id = UUID()
        Task { [weak self] in
            try? await Task.sleep(for: Self.answerTime)
            self?.waiting.removeValue(forKey: id)?.resume(returning: .unanswered)
        }
        return await withCheckedContinuation { waiting[id] = $0 }
    }

    /// The owner's answer to the question over the editor.
    func answer(allow: Bool) {
        guard let request else { return }
        if allow { self.allow(request.key) } else { refuse(request.key) }
    }

    func allow(_ key: String) {
        answers[key] = .allowed
        settle(key, .allowed)
    }

    func refuse(_ key: String) {
        answers[key] = .refused
        settle(key, .refused)
    }

    /// Back to asking for this photo (Stop Sharing This Photo).
    func forget(_ key: String) {
        answers[key] = nil
    }

    /// Every answer forgotten, and any question taken down: Claude turned off, or Ask Again.
    func reset() {
        answers = [:]
        request = nil
        resumeAll(.unanswered)
    }

    func clearLog() {
        objectWillChange.send()
        savedLog = []
        flash = nil
        cancelSave()
        UserDefaults.standard.removeObject(forKey: Self.logKey)
    }

    private func cancelSave() {
        saveTask?.cancel()
        saveTask = nil
    }

    /// Writes the log now, if a read is waiting to be written.
    private func saveLog() {
        guard saveTask != nil, let savedLog else { return }
        cancelSave()
        if let data = try? JSONEncoder().encode(savedLog) { UserDefaults.standard.set(data, forKey: Self.logKey) }
    }

    private func settle(_ key: String, _ decision: Decision) {
        guard request?.key == key else { return }
        request = nil
        resumeAll(decision)
    }

    private func resumeAll(_ decision: Decision) {
        let waiters = waiting
        waiting = [:]
        waiters.values.forEach { $0.resume(returning: decision) }
        if let attention {
            NSApp.cancelUserAttentionRequest(attention)
            self.attention = nil
        }
    }

    private func note(key: String, photo: String, what: String, _ decision: Decision) {
        let outcome: Entry.Outcome = switch decision {
        case .allowed: .shared
        case .refused: .refused
        case .unanswered, .moved: .unanswered
        }
        let entry = Entry(date: .now, key: key, photo: photo, what: what, outcome: outcome)
        lastRead[key] = entry
        // Read in (if it wasn't yet), then taken out to insert without copying it.
        var log = self.log
        savedLog = nil
        log.insert(entry, at: 0)
        if log.count > Self.logLimit { log.removeLast(log.count - Self.logLimit) }
        objectWillChange.send()
        savedLog = log
        // Written once a burst of reads is over (a turn often makes several), or as Lightsmith quits.
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.saveLog()
        }
        guard outcome == .shared else { return }
        flash = entry
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if self?.flash?.id == entry.id { self?.flash = nil }
        }
    }
}

extension EnvironmentValues {
    /// Settings › Claude's connection, for the editor's badge and question; nil where there is none.
    @Entry var claudeConnection: ClaudeConnection? = nil
}

// MARK: In the editor

/// Over the editor while Claude is on: the question when Claude asks to see this photo, and, once
/// Claude has come to this photo, a badge with what it last read, which flashes each read as it
/// happens and opens this photo's activity. Before Claude comes to a photo there's no badge.
struct ClaudeEditorOverlay: View {
    @ObservedObject var connection: ClaudeConnection
    @ObservedObject var access: ClaudeAccess
    let photoKey: String
    @State private var showingActivity = false

    var body: some View {
        if connection.enabled {
            VStack(spacing: 0) {
                if let request = access.request, request.key == photoKey {
                    question(request)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                Spacer(minLength: 0)
                if let shown = access.badge(for: photoKey) {
                    HStack {
                        badge(shown)
                        Spacer(minLength: 0)
                    }
                    .transition(.opacity)
                }
            }
            .padding(12)
            .animation(.easeInOut(duration: 0.2), value: access.request)
            .animation(.easeInOut(duration: 0.2), value: access.badge(for: photoKey) != nil)
        }
    }

    private func question(_ request: ClaudeAccess.Request) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Claude is asking to see this photo", systemImage: "sparkles")
                .font(.headline)
            Text("It could look at the picture, close up too, and read its sliders and histogram until Lightsmith quits. What Claude sees is sent to Anthropic as part of your conversation.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Don't Allow") { access.answer(allow: false) }
                Button("Allow") { access.answer(allow: true) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .frame(maxWidth: 440)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .padding(.top, 36)
    }

    private func badge(_ shown: ClaudeAccess.Badge) -> some View {
        let flash = access.flash.flatMap { $0.key == photoKey ? $0 : nil }
        return Button { showingActivity.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                Text(flash.map { "Claude viewed: \($0.what)" } ?? Self.text(shown))
                    .lineLimit(1)
            }
            .font(.caption)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(flash == nil ? Color.clear : Color.lightsmith, lineWidth: 1.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("What Claude can see of this photo, and what it has seen")
        .animation(.easeInOut(duration: 0.2), value: flash?.id)
        .popover(isPresented: $showingActivity, arrowEdge: .top) {
            ClaudePhotoActivity(connection: connection, access: access, photoKey: photoKey)
        }
    }

    private static func text(_ badge: ClaudeAccess.Badge) -> String {
        switch badge {
        case .viewed(let last): return "Claude viewed: \(last.what) · \(last.date.formatted(date: .omitted, time: .shortened))"
        case .canSee: return "Claude can see this photo"
        case .cannotSee: return "Claude can't see this photo"
        case .asked: return "Claude asked to see this photo"
        }
    }
}

/// The badge's popover: what Claude may see of this photo, a switch for it, and its reads.
struct ClaudePhotoActivity: View {
    @ObservedObject var connection: ClaudeConnection
    @ObservedObject var access: ClaudeAccess
    let photoKey: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Claude and this photo").font(.headline)
            switch (access.policy, access.answers[photoKey]) {
            case (.always, _):
                Text("Claude can see every photo you open without asking (Settings › Claude).")
                    .foregroundStyle(.secondary)
            case (.ask, .allowed):
                Text("You let Claude see this photo until Lightsmith quits.").foregroundStyle(.secondary)
                Button("Stop Sharing This Photo") { access.forget(photoKey) }
            case (.ask, let answer):
                Text(answer == .refused ? "You didn't let Claude see this photo." : "Claude will ask before it sees this photo.")
                    .foregroundStyle(.secondary)
                Button("Let Claude See This Photo") { access.allow(photoKey) }
            }
            Divider()
            let reads = access.log.filter { $0.key == photoKey }.prefix(12)
            if reads.isEmpty {
                Text("Claude hasn't asked for anything of this photo.").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("What Claude asked for").font(.subheadline.weight(.semibold))
                ForEach(reads) { ClaudeActivityRow(entry: $0, showPhoto: false) }
            }
            Divider()
            Text("What Claude sees is sent to Anthropic as part of your conversation.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                SettingsLink { Text("Claude Settings…") }
                Spacer()
                Button("Turn Off Claude") { connection.enabled = false }
            }
        }
        // The app's green, as plain text, is too dim on the popover's glass: standard grey
        // buttons with the label in the primary colour.
        .buttonStyle(.bordered)
        .tint(.primary)
        .padding(14)
        .frame(width: 320)
    }
}

/// One read in a log: when, what, and whether it was shared.
struct ClaudeActivityRow: View {
    let entry: ClaudeAccess.Entry
    let showPhoto: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(entry.outcome == .shared ? Color.lightsmith : .secondary)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(showPhoto ? "\(entry.photo): \(entry.what)" : entry.what)
                    .lineLimit(2)
                Text(detail).foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }

    private var icon: String {
        switch entry.outcome {
        case .shared: return "eye"
        case .refused: return "eye.slash"
        case .unanswered: return "questionmark.circle"
        }
    }

    private var detail: String {
        let when = entry.date.formatted(date: Calendar.current.isDateInToday(entry.date) ? .omitted : .abbreviated, time: .shortened)
        switch entry.outcome {
        case .shared: return when
        case .refused: return "\(when) · not allowed"
        case .unanswered: return "\(when) · not answered"
        }
    }
}
