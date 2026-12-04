import Foundation

/// The editor's render loop: the newest settings win, one render at a time.
///
/// `setNeedsRender()` asks for a render. If one is running, another follows it once it's done,
/// built from the state at that moment (`makeJob`), so a slider dragged faster than the picture
/// renders skips the values in between rather than queueing them. Each job runs on `run`'s queue
/// (`Background.editor` by default) marked as interactive (`EnginePriority`): background
/// measuring gives way to it. `deliver` gets each result on the main actor.
@MainActor
public final class RenderLoop<Output: Sendable> {
    public typealias Job = @Sendable () -> Output

    /// `makeJob`: the work for the current state, or nil to render nothing now.
    public init(run: @escaping @Sendable (@escaping Job) async -> Output = { job in await Background.editor(job) },
                makeJob: @escaping @MainActor () -> Job?,
                deliver: @escaping @MainActor (Output) -> Void) {
        self.run = run
        self.makeJob = makeJob
        self.deliver = deliver
    }

    /// Asks for a render of the current state.
    public func setNeedsRender() {
        pending = true
        guard !running else { return }
        running = true
        Task { await loop() }
    }

    /// Whether a render is under way (or about to start).
    public var isRendering: Bool { running }

    private let run: @Sendable (@escaping Job) async -> Output
    private let makeJob: @MainActor () -> Job?
    private let deliver: @MainActor (Output) -> Void
    private var pending = false
    private var running = false

    private func loop() async {
        while pending {
            pending = false
            guard let job = makeJob() else { continue }
            let output = await run { EnginePriority.interactive(job) }
            deliver(output)
        }
        running = false
    }
}
