import CoreGraphics
import Foundation

/// What the keep queue needs from the culling model: which file an id names now, and the work
/// of keeping one frame. The queue only does the sequencing (one at a time, counts, stop,
/// retry, waiting for access), so it can be tested without a camera.
@MainActor
public protocol KeepQueueHost: AnyObject {
    /// The exact file `id` names now (`Shot.key`); nil if there's no such frame.
    func keepKey(of id: String) -> String?
    func isKept(_ id: String) -> Bool
    /// The frame's thumbnail, for the bar.
    func keepThumbnail(of id: String) -> CGImage?
    /// Keeps one frame and records it. Calls `prefetchNext` once its own RAW is in hand, so the
    /// next frame downloads while this one renders. Throws `CancellationError` when stopped.
    func keep(id: String, key: String, prefetchNext: @escaping @MainActor () -> Void) async throws
    /// Fetches a frame's RAW ahead of keeping it.
    func prefetch(_ id: String) async
    /// See `KeepDestination.isUnavailable`.
    func isUnavailable(_ error: Error) -> Bool
    /// The destination's name for the log ("Lightsmith Library").
    var destinationName: String { get }
    func record(_ text: String)
}

/// Keeps selections one at a time in the background (see the host's `keep` for the work:
/// on the iPhone about 4 s per pick). The next pick's RAW downloads while this one
/// renders.
///
/// Survives unplugging: the host waits for the camera to come back. Ending the session (or a
/// different camera) clears the queue.
@MainActor
public final class KeepQueue: ObservableObject {
    public struct Progress: Equatable {
        public enum State: Equatable {
            case running
            case finished
            case stopped
            /// The destination can't take keeps for now (the library isn't open): Try Again.
            case blocked
        }

        /// What the bar shows: the state, with a finished run split by whether all saved.
        public enum Phase: Equatable { case saving, done, partial, stopped, blocked }

        public var state = State.running
        public var total = 0
        /// Attempted so far (saved or failed).
        public var done = 0
        /// The photo being saved, for the bar.
        public var current: CGImage?
        public var failures: [Failure] = []

        public var savedCount: Int { done - failures.count }
        /// 1-based position of the photo being saved.
        public var position: Int { min(done + 1, total) }

        public var phase: Phase {
            switch state {
            case .running: return .saving
            case .finished: return failures.isEmpty ? .done : .partial
            case .stopped: return .stopped
            case .blocked: return .blocked
            }
        }

        init(total: Int) {
            self.total = total
        }

        /// The image counts as changed only when it's a different image, as `UIImage` compared.
        public static func == (a: Progress, b: Progress) -> Bool {
            a.state == b.state && a.total == b.total && a.done == b.done && a.current === b.current
                && a.failures == b.failures
        }
    }

    public struct Failure: Equatable, Sendable {
        public let id: String
        public let reason: String
    }

    private struct Item: Equatable {
        let id: String
        /// The exact file queued, so a reused DSCF number on a swapped card isn't saved instead.
        let key: String
    }

    /// Nil when there's nothing to show.
    @Published public private(set) var progress: Progress?

    /// The host owns this queue and resets it before going away.
    private unowned let host: KeepQueueHost
    private var pending: [Item] = []
    /// Keys being saved right now, across runs: a stopped run may still be finishing one, and
    /// it mustn't be queued (and saved) again meanwhile.
    private var inFlight: Set<String> = []
    private var worker: Task<Void, Never>?
    private var prefetch: Task<Void, Never>?
    /// Bumped whenever a run is stopped or replaced; a run that finishes late only touches
    /// state if it's still current.
    private var generation = 0

    public init(host: KeepQueueHost) {
        self.host = host
    }

    /// Queues the given selections (skipping ones saved, queued or being saved) and starts.
    public func save(_ ids: [String]) {
        let items = ids.compactMap { id -> Item? in
            guard let key = host.keepKey(of: id), !host.isKept(id), !inFlight.contains(key) else { return nil }
            return Item(id: id, key: key)
        }
        .filter { !pending.contains($0) }
        guard !items.isEmpty else { return }
        pending += items
        // Queued again after failing (e.g. merged again after its merge was cleared): forget
        // the failed attempt, so the bar doesn't still report it once this one saves.
        let requeued = Set(items.map(\.id))
        if let stale = progress?.failures.filter({ requeued.contains($0.id) }).count, stale > 0 {
            progress?.failures.removeAll { requeued.contains($0.id) }
            progress?.done -= stale
            progress?.total -= stale
        }

        switch progress?.state {
        case .running:
            progress?.total += items.count
        case .blocked:
            progress?.total = (progress?.done ?? 0) + pending.count
        default:
            // Count everything still to do, including items a blocked run left behind.
            progress = Progress(total: pending.count)
        }
        startIfNeeded()
    }

    /// Drops a deselected, unsaved frame from the queue.
    public func unqueue(key: String) {
        // Already being written: it'll be kept (and selected again) regardless.
        guard !inFlight.contains(key), let index = pending.firstIndex(where: { $0.key == key }) else { return }
        pending.remove(at: index)
        progress?.total -= 1
        if progress?.total == progress?.done, progress?.state == .running {
            progress?.state = .finished
        }
    }

    /// Stops after the current photo; the rest stay unsaved (and selected).
    public func cancel() {
        stopRun()
        pending = []
        if progress?.state == .running { progress?.state = .stopped }
    }

    public func retryFailed() {
        let ids = progress?.failures.map(\.id) ?? []
        progress = nil
        save(ids)
    }

    /// After access was granted (blocked), carry on with what's left.
    public func resume() {
        guard progress?.state == .blocked else { return }
        progress?.state = .running
        startIfNeeded()
    }

    public func dismiss() {
        guard progress?.state != .running else { return }
        if progress?.state == .blocked { pending = [] }
        progress = nil
    }

    /// The session ended: drop everything (kept photos stay kept).
    public func reset() {
        stopRun()
        pending = []
        progress = nil
    }

    // MARK: Work

    private func stopRun() {
        generation += 1
        worker?.cancel()
        worker = nil
        prefetch?.cancel()
        prefetch = nil
    }

    private func startIfNeeded() {
        guard worker == nil, progress?.state == .running, !pending.isEmpty else { return }
        generation += 1
        let run = generation
        worker = Task { [weak self] in
            await self?.run(run)
            guard let self, self.generation == run else { return }
            self.worker = nil
            self.startIfNeeded()
        }
    }

    private func run(_ run: Int) async {
        while !Task.isCancelled, generation == run, let item = pending.first {
            progress?.current = host.keepThumbnail(of: item.id)
            inFlight.insert(item.key)
            var failure: String?
            do {
                try await host.keep(id: item.id, key: item.key) { [weak self] in self?.prefetchNext() }
            } catch let error where host.isUnavailable(error) {
                inFlight.remove(item.key)
                guard generation == run else { return }
                // Nothing else will save either; keep the queue for after it's allowed.
                progress?.state = .blocked
                progress?.current = nil
                host.record("Save: \(host.destinationName) access not granted.")
                return
            } catch is CancellationError {
                inFlight.remove(item.key)
                return
            } catch {
                failure = error.localizedDescription
                host.record("Save \(item.id) failed: \(error.localizedDescription)")
            }
            inFlight.remove(item.key)
            // A stopped or replaced run doesn't touch the new run's queue or counts.
            guard generation == run else { return }
            if let failure { progress?.failures.append(Failure(id: item.id, reason: failure)) }
            pending.removeAll { $0 == item }
            progress?.done += 1
        }
        guard generation == run else { return }
        progress?.current = nil
        if progress?.state == .running, pending.isEmpty { progress?.state = .finished }
    }

    /// Fetches the next selection's RAW while the current one renders (camera and CPU in
    /// parallel).
    private func prefetchNext() {
        prefetch?.cancel()
        if let next = pending.dropFirst().first {
            let host = self.host
            prefetch = Task { await host.prefetch(next.id) }
        }
    }
}
