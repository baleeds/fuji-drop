import FujiDropKit
import SwiftUI

/// Vectorscope and luma waveform side by side, styled after Scopes 2 (the owner's desktop tool).
struct ScopesPanel: View {
    @ObservedObject var model: EditorModel
    /// Watched on its own: the traces change for each step of a pan.
    @ObservedObject var traces: ScopeTraces

    var body: some View {
        HStack(spacing: 8) {
            Vectorscope(trace: traces.current.vector, zoom: model.scopeZoom)
                .aspectRatio(1, contentMode: .fit)
                .onTapGesture {
                    Haptics.selection()
                    model.scopeZoom = model.scopeZoom == 1 ? 2 : 1
                }
                .accessibilityLabel("Vectorscope")
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Switches between normal and 2× zoom")
            Waveform(trace: traces.current.waveform)
                .accessibilityLabel("Luma waveform")
        }
    }
}
