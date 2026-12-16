import QuartzCore
import UIKit

/// The editor's haptics, all played from here: picking something, a result landing, a reset,
/// and a slider's clicks.
@MainActor
enum Haptics {
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let notificationGenerator = UINotificationFeedbackGenerator()
    private static let lightGenerator = UIImpactFeedbackGenerator(style: .light)
    private static let mediumGenerator = UIImpactFeedbackGenerator(style: .medium)
    private static let softGenerator = UIImpactFeedbackGenerator(style: .soft)
    private static let notchGenerator = UIImpactFeedbackGenerator(style: .rigid)
    private static var lastNotch: CFTimeInterval = 0

    /// Something picked from a set: a tool, a stock, a mask, an aspect, a scope zoom.
    static func selection() { selectionGenerator.selectionChanged() }
    /// Work finished and applied (Auto, white balance from the dropper, a save).
    static func success() { notificationGenerator.notificationOccurred(.success) }
    /// It didn't work (Auto failed, a grey point too dark or bright).
    static func warning() { notificationGenerator.notificationOccurred(.warning) }
    /// Values put back: a tool's Reset, Reset All, Undo.
    static func reset() { mediumGenerator.impactOccurred() }
    /// A small change of state: a turn or flip, a slider landing on or double-tapped back to
    /// its start.
    static func tick() { lightGenerator.impactOccurred() }
    /// A slider taken hold of: a soft bump as the drag starts.
    static func grip() { softGenerator.impactOccurred(intensity: 0.7) }
    /// A slider's drag starting: wakes the engine so the first click isn't late.
    static func prepareNotch() { notchGenerator.prepare() }
    /// A slider's value changing under a drag: a crisp click, `intensity` 0…1, spaced at least
    /// 25 ms apart (the most the engine plays distinctly; a fast drag feels as a fine rumble).
    static func notch(intensity: Double) {
        let now = CACurrentMediaTime()
        guard now - lastNotch > 0.025 else { return }
        lastNotch = now
        notchGenerator.impactOccurred(intensity: intensity)
    }
    /// The picture switching to and from the original (press and hold).
    static func peek() { softGenerator.impactOccurred() }
}
