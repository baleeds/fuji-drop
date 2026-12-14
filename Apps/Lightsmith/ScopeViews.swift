import LightsmithKit
import SwiftUI

/// What the editor shows above the sliders: the vectorscope and waveform, the histogram, or
/// nothing. The scope button steps through them in that order.
enum EditorScopeView: String, CaseIterable {
    case scopes, histogram, off

    var next: EditorScopeView {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }

    var symbol: String {
        switch self {
        case .scopes: "scope"
        case .histogram: "chart.bar.xaxis"
        case .off: "circle.dashed"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .scopes: "Scopes: vectorscope and waveform"
        case .histogram: "Scopes: histogram"
        case .off: "Scopes: off"
        }
    }

    /// Before there were three, scopes were on or off (`editorShowsScopes`): that choice stands.
    static var stored: EditorScopeView {
        UserDefaults.standard.object(forKey: "editorShowsScopes") as? Bool == false ? .off : .scopes
    }
}

/// The scopes in the space above the sliders, each on its own tile as on the Mac: the
/// vectorscope and luma waveform side by side, or the histogram across the width.
struct ScopesPanel: View {
    @ObservedObject var model: EditorModel
    /// Watched on its own: the traces change for each step of a pan.
    @ObservedObject var traces: ScopeTraces
    let showing: EditorScopeView

    var body: some View {
        if showing == .histogram {
            HistogramGraph(histogram: traces.current.histogram)
                .equatable()
                .accessibilityLabel("Histogram")
        } else {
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
}
