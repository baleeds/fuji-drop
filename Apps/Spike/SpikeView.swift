import UIKit
import LightsmithKit
import SwiftUI

struct SpikeView: View {
    @StateObject private var model = SpikeModel()
    @StateObject private var folder = FolderProbe()
    @StateObject private var drive = DriveProbe.shared

    var body: some View {
        NavigationStack {
            SpikeContent(model: model, camera: model.camera, folder: folder, drive: drive)
                .navigationTitle("X-T1 Spike")
        }
    }
}

/// Split out so it can observe both the model and the camera session.
private struct SpikeContent: View {
    @ObservedObject var model: SpikeModel
    @ObservedObject var camera: CameraSession
    // Observed so the Share report button's text stays current.
    @ObservedObject var folder: FolderProbe
    @ObservedObject var drive: DriveProbe
    @State private var zoomed: SpikeModel.Thumb?
    @State private var comparing: RAWProbe.Comparison?
    @State private var confirmSetClock = false
    @State private var copied = false
    @State private var renderPrototype = ProcessInfo.processInfo.arguments.contains("-renderPrototype")

    var body: some View {
        List {
            Section("Render spike") {
                Button("Metal render prototype") { renderPrototype = true }
            }
            checklist
            connectSection
            thumbnailSection
            saveSection
            clockSection
            rawSection
            FolderProbeSection(probe: folder)
            DriveProbeSection(probe: drive)
            reportSection
            logSection
        }
        .disabled(model.busy)
        .fullScreenCover(isPresented: $renderPrototype) { RenderPrototypeView() }
        .overlay { if model.busy { ProgressView().controlSize(.large) } }
        .onChange(of: camera.phase) { model.refreshConnectionCheck() }
        .onChange(of: camera.files.count) { model.refreshConnectionCheck() }
        .sheet(item: $zoomed) { ActualPixelsView(thumb: $0) }
        .sheet(item: $comparing) { CompareView(comparison: $0) }
        .confirmationDialog("Set the camera clock to this phone's time?", isPresented: $confirmSetClock, titleVisibility: .visible) {
            Button("Set camera clock") { Task { await model.testSetClock() } }
        } message: {
            Text("Writes the X-T1's date/time property over PTP. You can change it back in the camera menu.")
        }
    }

    // MARK: Sections

    private var checklist: some View {
        Section("Risks to test first") {
            ForEach(model.checks) { check in
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(check.status.rawValue)  \(check.id). \(check.title)").font(.subheadline.weight(.semibold))
                    if !check.detail.isEmpty {
                        Text(check.detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
            }
        }
    }

    private var connectSection: some View {
        Section {
            LabeledContent("Status", value: phaseText)
            LabeledContent("Contents access", value: camera.contentsAuthorization)
            LabeledContent("Control access", value: camera.controlAuthorization)
            if camera.phase != .idle {
                Button("Reset control access and ask again") { Task { await camera.resetControlAuthorization() } }
            }
            if camera.catalogComplete {
                LabeledContent("Files / shots / pairs",
                               value: "\(camera.files.count) / \(camera.shots.count) / \(camera.shots.filter(\.isComplete).count)")
            }
            if camera.phase == .idle {
                Button("Connect to camera") { Task { await model.connect() } }
            } else {
                Button("Disconnect", role: .destructive) { camera.stop() }
            }
        } header: {
            Text("1. Connect")
        } footer: {
            Text("X-T1: set USB mode to MTP(PTP) (not PC SHOOT), connect with a USB-C cable, turn the camera on.")
        }
    }

    private var thumbnailSection: some View {
        Section {
            Button("Fetch last 12 thumbnails") { Task { await model.testThumbnails() } }
                .disabled(!camera.catalogComplete)
            if !model.thumbs.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 8) {
                        ForEach(model.thumbs) { thumb in
                            ThumbCell(thumb: thumb, selected: model.selected == thumb.basename)
                                .onTapGesture { model.selected = thumb.basename }
                                .onLongPressGesture { zoomed = thumb }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(height: 130)
                Text("Tap to select a shot, long-press to view at 100%.").font(.caption).foregroundStyle(.secondary)
            }
            if let shot = model.selectedShot {
                Button("Download in-camera JPEG of \(shot.basename)") { Task { await model.downloadSelectedJPEG() } }
                    .disabled(shot.jpeg == nil)
            }
            if let jpeg = model.downloadedJPEG {
                Button("View \(jpeg.source) at 100% (\(jpeg.sizeText), \(jpeg.millis) ms)") { zoomed = jpeg }
            }
            Button("Read embedded preview from last 5 RAFs") { Task { await model.testRAFPreviews() } }
                .disabled(!camera.catalogComplete)
            if !model.rafPreviews.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 8) {
                        ForEach(model.rafPreviews) { thumb in
                            ThumbCell(thumb: thumb, selected: model.selected == thumb.basename)
                                .onTapGesture { model.selected = thumb.basename }
                                .onLongPressGesture { zoomed = thumb }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(height: 130)
            }
        } header: {
            Text("2. Preview size")
        } footer: {
            Text("The embedded preview is read straight out of the RAF without downloading the whole file. Long-press any image to view it at 100%.")
        }
    }

    private var saveSection: some View {
        Section {
            Button("Save \(model.selectedShot?.basename ?? "latest RAW shot") to Photos as RAW+JPEG") {
                Task { await model.testSavePair() }
            }
            .disabled(!camera.catalogComplete)
        } header: {
            Text("3. RAW+JPEG to Photos")
        } footer: {
            Text("Uses the in-camera JPEG if there is one; otherwise renders a full-size JPEG from the RAF on the phone. Afterwards, check Photos shows one RAW+JPEG item with the right date and colors.")
        }
    }

    private var clockSection: some View {
        Section {
            Button("Read camera clock (PTP)") { Task { await model.testReadClock() } }
                .disabled(camera.camera == nil)
            Button("Set camera clock to phone time…") { confirmSetClock = true }
                .disabled(model.cameraClock == nil)
            if let clock = model.cameraClock {
                LabeledContent("Camera clock", value: clock)
            }
        } header: {
            Text("4. Clock over PTP")
        }
    }

    private var rawSection: some View {
        Section {
            Button("Analyze \(model.selectedShot?.basename ?? "latest RAW shot") RAW rendering") {
                Task { await model.testRAWRendering() }
            }
            .disabled(!camera.catalogComplete)
            ForEach(model.rawResults.reversed()) { result in
                VStack(alignment: .leading, spacing: 6) {
                    Text(result.basename).font(.subheadline.weight(.semibold))
                    Text(result.headline).font(.caption.monospaced())
                    ForEach(result.comparisons) { comparison in
                        Button { comparing = comparison } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(comparison.title).font(.caption.weight(.semibold))
                                HStack(spacing: 6) {
                                    ForEach(comparison.variants) { variant in
                                        VStack(spacing: 2) {
                                            Image(uiImage: variant.image).resizable().scaledToFit()
                                                .frame(width: 100, height: 75)
                                                .background(Color.secondary.opacity(0.1))
                                            Text(variant.label).font(.caption2)
                                        }
                                    }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    DisclosureGroup("Details") {
                        ForEach(Array(result.lines.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    .font(.caption)
                }
            }
        } header: {
            Text("5. RAW rendering (editor)")
        } footer: {
            Text("Select a RAW shot above, then analyze it. Takes about 15 s. Run it on several kinds of shot: fine texture (foliage, grass), high ISO (3200+), a DR400 shot, one with bright skies or blown highlights, and one from your widest lens. Tap a comparison to flip between versions.")
        }
    }

    private var reportSection: some View {
        Section {
            Button(copied ? "Copied" : "Copy report") {
                UIPasteboard.general.string = fullReport
                copied = true
            }
            ShareLink("Share report", item: fullReport)
        } footer: {
            Text("Paste the report back into Claude Code to plan the next step.")
        }
    }

    private var logSection: some View {
        Section("Log") {
            ForEach(camera.log.reversed()) { line in
                VStack(alignment: .leading) {
                    Text(line.date.formatted(date: .omitted, time: .standard)).font(.caption2).foregroundStyle(.secondary)
                    Text(line.text).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
        }
    }

    private var fullReport: String { model.report + "\n\n" + folder.report + "\n\n" + drive.report }

    private var phaseText: String {
        switch camera.phase {
        case .idle: return "Idle"
        case .waitingForAuthorization: return "Waiting for permission"
        case .searching: return "Searching for camera"
        case .opening(let n): return "Opening \(n)"
        case .loadingCatalog(let n): return "Loading \(n) catalog"
        case .ready(let n): return "Ready: \(n)"
        case .failed(let r): return "Failed: \(r)"
        }
    }
}

private struct ThumbCell: View {
    let thumb: SpikeModel.Thumb
    let selected: Bool

    var body: some View {
        VStack(spacing: 2) {
            Group {
                if let image = thumb.image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.red)
                }
            }
            .frame(width: 120, height: 90)
            .background(Color.secondary.opacity(0.1))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(selected ? Color.accentColor : .clear, lineWidth: 3))
            Text(thumb.sizeText).font(.caption2.monospacedDigit())
            Text(thumb.basename).font(.caption2).foregroundStyle(.secondary)
        }
    }
}

/// Shows an image at one image pixel per screen pixel, the honest way to judge focus.
private struct ActualPixelsView: View {
    let thumb: SpikeModel.Thumb
    @Environment(\.displayScale) private var scale
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView([.horizontal, .vertical]) {
                if let image = thumb.image {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: thumb.pixelSize.width / scale, height: thumb.pixelSize.height / scale)
                }
            }
            .navigationTitle("\(thumb.source) · \(thumb.sizeText)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

/// Flips between versions of the same image (at 100% for crops) so differences stand out.
/// Switching keeps the scroll position, since all versions are the same size.
private struct CompareView: View {
    let comparison: RAWProbe.Comparison
    @State private var index = 0
    @State private var actualPixels: Bool
    @Environment(\.displayScale) private var scale
    @Environment(\.dismiss) private var dismiss

    init(comparison: RAWProbe.Comparison) {
        self.comparison = comparison
        _actualPixels = State(initialValue: comparison.actualPixels)
    }

    var body: some View {
        let variant = comparison.variants[index]
        NavigationStack {
            VStack(spacing: 8) {
                Picker("Version", selection: $index) {
                    ForEach(Array(comparison.variants.enumerated()), id: \.offset) { i, v in
                        Text(v.label).tag(i)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                Text(comparison.note).font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                if actualPixels {
                    ScrollView([.horizontal, .vertical]) {
                        Image(uiImage: variant.image)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: variant.pixelSize.width / scale, height: variant.pixelSize.height / scale)
                    }
                } else {
                    Image(uiImage: variant.image).resizable().scaledToFit()
                    Spacer(minLength: 0)
                }
            }
            .navigationTitle(comparison.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(actualPixels ? "Fit" : "100%") { actualPixels.toggle() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
