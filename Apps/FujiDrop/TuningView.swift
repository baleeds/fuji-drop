import FujiDropKit
import SwiftUI
import UIKit

/// Settings. Moment grouping is a preset (Fewer / Balanced / More moments); the thresholds
/// behind it show with "Show grouping details". Changes regroup the open day immediately.
struct TuningView: View {
    @Binding var grouper: MomentGrouper
    let camera: FujiCamera
    let cacheUsage: PreviewCache.Usage
    let log: [CameraSession.LogLine]
    let clearCache: () -> Void
    /// Ends the camera session; nil when there isn't one.
    let disconnect: (() -> Void)?
    @AppStorage("showGroupingDetails") private var showDetails = false
    @AppStorage(SaveFormat.key) private var saveFormat = SaveFormat.raf
    @AppStorage(SaveFormat.keepRAFKey) private var keepRAF = false
    @AppStorage(EditorModel.filmEngineKey) private var filmEngine = false
    @State private var confirmClear = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Moments", selection: preset) {
                        Text("Fewer").tag(MomentGrouper.Preset?.some(.fewer))
                        Text("Balanced").tag(MomentGrouper.Preset?.some(.balanced))
                        Text("More").tag(MomentGrouper.Preset?.some(.more))
                    }
                    .pickerStyle(.segmented)
                    Toggle("Show grouping details", isOn: $showDetails)
                } header: {
                    Text("Moments")
                } footer: {
                    Text(presetDescription)
                }
                if showDetails { details }
                if camera.supportsXTransProcessing {
                    savingSection
                } else {
                    Section {
                        LabeledContent("Save RAW as", value: "RAF (original)")
                    } header: {
                        Text("Saving")
                    } footer: {
                        Text("Saves the camera's RAF with a JPEG. DNG saving and Merge need an X-Trans sensor, which the \(camera.model) doesn't have.")
                    }
                }
                Section {
                    LabeledContent("Saved previews",
                                   value: "\(cacheUsage.files) · \(ByteCountFormatter.string(fromByteCount: cacheUsage.bytes, countStyle: .file))")
                    Button("Clear saved previews", role: .destructive) { confirmClear = true }
                        .disabled(cacheUsage.files == 0)
                } header: {
                    Text("Storage")
                } footer: {
                    Text("Previews and each shot's analysis (grouping, scores, faces) are kept so reconnecting is instant. Clearing them makes everything be read and measured again. Ones unused for 30 days are removed automatically, and the total is capped at 500 MB. iOS may also clear them when storage is low.")
                }
                Section {
                    Toggle("Film engine", isOn: $filmEngine)
                } header: {
                    Text("Developer")
                } footer: {
                    Text("Work in progress. New edits start on the Standard film stock (the usual look, rendered by the film engine), and the editor opens on the Stock tool. Edits made this way may open differently once the film engine is finished.")
                }
                Section {
                    NavigationLink("Log (\(log.count))") { LogView(log: log) }
                    NavigationLink("Acknowledgements") { AcknowledgementsView() }
                    if let disconnect {
                        Button("Disconnect camera", role: .destructive, action: disconnect)
                    }
                }
            }
            .confirmationDialog("Clear saved previews?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Clear", role: .destructive, action: clearCache)
            } message: {
                Text("They'll be read from the camera again next time.")
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    private var savingSection: some View {
        Section {
            Picker("Save RAW as", selection: $saveFormat) {
                Text("RAF (original)").tag(SaveFormat.raf)
                Text("DNG (sharper detail)").tag(SaveFormat.dng)
            }
            if saveFormat == .dng {
                Toggle("Also keep RAF files", isOn: $keepRAF)
            }
        } header: {
            Text("Saving")
        } footer: {
            Text(saveFormat == .raf
                 ? "Saves the camera's RAF with a JPEG, as Photos imports from a camera."
                 : "Converts each photo on the phone (a few seconds): sharper fine detail and less false colour than Apple's RAW engine, with a JPEG from the same conversion. Photos keeps one RAW per photo, so the RAF isn't in Photos; turn on Also keep RAF files to copy originals to Keepers' folder in the Files app. Fujifilm camera profiles in Lightroom may not apply to the DNG.")
        }
    }

    /// The thresholds behind the presets, for fine-tuning ("Custom" when they match none).
    @ViewBuilder private var details: some View {
        Section {
            row("Burst gap", value: $grouper.burstGap, range: 0.5...10, step: 0.5, format: "%.1f s")
            row("Split above Δ", value: float($grouper.splitDistance), range: 0.1...1.5, step: 0.05, format: "%.2f")
        } header: {
            Text(grouper.preset == nil ? "Custom: frames close in time" : "Frames close in time")
        } footer: {
            Text("Frames within the burst gap stay together unless they look more different than the split distance.")
        }
        Section {
            row("Join gap", value: $grouper.joinGap, range: 10...900, step: 10, format: "%.0f s")
            row("Join below Δ", value: float($grouper.joinDistance), range: 0.05...1.0, step: 0.05, format: "%.2f")
        } header: {
            Text("Frames further apart")
        } footer: {
            Text("Frames up to the join gap apart rejoin a moment only if they look this similar.")
        }
        Section {
            Button("Reset to Balanced") { grouper = MomentGrouper(preset: .balanced) }
            LabeledContent("Current", value: summary).font(.caption.monospaced())
        } footer: {
            Text("Details also show each frame's file name, time gap and visual distance (Δ) from the previous frame.")
        }
    }

    /// The preset the grouping matches; nil (no segment) for custom values from the sliders.
    private var preset: Binding<MomentGrouper.Preset?> {
        Binding(get: { grouper.preset },
                set: { if let p = $0 { grouper = MomentGrouper(preset: p) } })
    }

    private var presetDescription: String {
        switch grouper.preset {
        case .fewer: return "Groups generously: bursts and retakes of the same scene become one moment."
        case .balanced: return "Bursts and close retakes are one moment; a new scene starts a new one."
        case .more: return "Splits finely: similar shots seconds apart stay separate moments."
        case nil: return "Custom grouping from the sliders below. Pick a preset to go back."
        }
    }

    private var summary: String {
        String(format: "burst %.1fs split %.2f join %.0fs/%.2f",
               grouper.burstGap, grouper.splitDistance, grouper.joinGap, grouper.joinDistance)
    }

    private func row(_ title: String, value: Binding<Double>, range: ClosedRange<Double>,
                     step: Double, format: String) -> some View {
        VStack(alignment: .leading) {
            LabeledContent(title, value: String(format: format, value.wrappedValue))
            Slider(value: value, in: range, step: step)
        }
    }

    private func float(_ binding: Binding<Float>) -> Binding<Double> {
        Binding(get: { Double(binding.wrappedValue) }, set: { binding.wrappedValue = Float($0) })
    }
}

/// Notices for third-party code (LibRaw, under CDDL 1.0, and the code it includes).
private struct AcknowledgementsView: View {
    var body: some View {
        List(Acknowledgements.notices) { notice in
            Section(notice.title) {
                Text(notice.text).font(.caption).textSelection(.enabled)
            }
        }
        .navigationTitle("Acknowledgements")
    }
}

/// The camera/import log, newest first, with a copy button for pasting into a bug report.
private struct LogView: View {
    let log: [CameraSession.LogLine]
    @State private var copied = false

    var body: some View {
        List(log.reversed()) { line in
            VStack(alignment: .leading, spacing: 2) {
                Text(line.date.formatted(date: .omitted, time: .standard))
                    .font(.caption2).foregroundStyle(.secondary)
                Text(line.text).font(.caption.monospaced()).textSelection(.enabled)
            }
        }
        .navigationTitle("Log")
        .toolbar {
            Button(copied ? "Copied" : "Copy") {
                let fmt = Date.FormatStyle().hour().minute().second()
                UIPasteboard.general.string = log
                    .map { "\($0.date.formatted(fmt))  \($0.text)" }
                    .joined(separator: "\n")
                copied = true
            }
        }
    }
}
