import LightsmithKit
import SwiftUI

extension View {
    /// Library indexing waits while this scroll view scrolls (and stops waiting for it once
    /// it's gone), so indexing never costs a frame.
    func pausesIndexingWhileScrolling(_ session: LibrarySession) -> some View {
        modifier(IndexingScrollPause(session: session))
    }
}

private struct IndexingScrollPause: ViewModifier {
    let session: LibrarySession
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onScrollPhaseChange { _, phase in session.libraryScrolling(phase.isScrolling, scroller: id) }
            .onDisappear { session.libraryScrolling(false, scroller: id) }
    }
}
