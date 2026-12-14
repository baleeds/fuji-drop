import LightsmithKit
import SwiftUI
import UIKit

/// Keeping picks into the library, as a job's bar (`ActivityBar`) at the bottom of every screen:
/// progress, the photo being kept, Stop; then what was kept, or the failures with Retry. Drawn above the reconnect overlay, so it says when keeping is waiting for
/// the camera.
struct SaveBar: View {
    @ObservedObject var saves: KeepQueue
    let waitingForCamera: Bool
    /// When the photo being kept started, and how long the run's photos have taken: the bar
    /// fills steadily through each photo instead of jumping only when one finishes.
    @State private var photoStarted = Date()
    @State private var runStarted = Date()

    var body: some View {
        ActivityBar(activity: saves.progress.map(activity))
            .onChange(of: saves.progress?.done) { old, new in
                if old == nil || new == 0 || (new ?? 0) < (old ?? 0) { runStarted = Date() }
                photoStarted = Date()
            }
    }

    /// The shared keeping line (`KeepQueue.Progress.activity`), with the iPhone's extras: the
    /// bar paced through each photo and the camera pause.
    private func activity(_ p: KeepQueue.Progress) -> Activity {
        var a = p.activity(saves)
        if p.phase == .saving {
            // Through the current photo by time: the run's average so far (4 s to start, a
            // keep's usual time on the phone).
            let average = p.done > 0 ? max(1, photoStarted.timeIntervalSince(runStarted) / Double(p.done)) : 4
            a.progress?.paced = .init(started: photoStarted, seconds: average)
            if waitingForCamera { a.detail = "Paused until the camera is back" }
        }
        return a
    }
}
