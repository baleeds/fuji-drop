import FujiDropKit
import SwiftUI

/// All frames of one moment, full width, top to bottom. Tap a frame to zoom.
struct MomentDetailView: View {
    @ObservedObject var model: ImportModel
    let ids: [String]
    @AppStorage("showGroupingDetails") private var showDetails = false
    @State private var viewing: String?

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 3) {
                ForEach(ids, id: \.self) { id in
                    PreviewImage(shot: model.shots[id])
                        .aspectRatio(model.aspect(id, clamped: false), contentMode: .fit)
                        .frame(maxWidth: .infinity)
                        .overlay(alignment: .bottomLeading) {
                            if showDetails { PhotoLabel(title: details(id)) }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { viewing = id }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: Binding(get: { viewing.map { Viewing(id: $0) } }, set: { viewing = $0?.id })) { v in
            PreviewSheet(shot: model.shots[v.id], log: { model.camera.record($0) })
        }
    }

    private var title: String {
        let time = ids.first.flatMap { model.shots[$0]?.date }?.formatted(date: .omitted, time: .shortened) ?? ""
        return ids.count == 1 ? time : "\(time) · \(ids.count) frames"
    }

    /// Calibration info: file name, time gap and visual distance from the previous frame.
    private func details(_ id: String) -> String {
        let step = model.stepFromPrevious(id)
        var parts = [id]
        if let gap = step.gap { parts.append(String(format: "+%.0f s", gap)) }
        if let d = step.distance { parts.append(String(format: "Δ %.2f", d)) }
        return parts.joined(separator: " · ")
    }

    private struct Viewing: Identifiable { let id: String }
}

/// The full 1920×1280 preview, zoomable. The Masks menu (spike) tints a scene-model mask.
private struct PreviewSheet: View {
    let shot: ImportModel.Shot?
    let log: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var maskGroup: SceneGroup?
    @State private var edges: SceneMaskOverlay.Edges = .refined
    @State private var overlay: SceneMaskOverlay.Result?
    @State private var working = false

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ScrollView([.horizontal, .vertical]) {
                    if let image = overlay?.image ?? shot?.previewURL.flatMap({ UIImage(contentsOfFile: $0.path) }) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(width: geo.size.width * scale, height: geo.size.height * scale)
                            .gesture(MagnifyGesture().onChanged { scale = max(1, min(4, $0.magnification)) })
                            .onTapGesture(count: 2) { scale = scale > 1 ? 1 : 2.5 }
                    } else {
                        Text("Preview not loaded yet").foregroundStyle(.secondary)
                    }
                }
            }
            .background(.black)
            .overlay(alignment: .bottom) {
                if working {
                    ProgressView().tint(.white).padding()
                } else if let caption = overlay?.caption {
                    PhotoLabel(title: caption).padding(.bottom, 24)
                }
            }
            .navigationTitle(shot?.id ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { masksMenu }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .task(id: "\(maskGroup?.rawValue ?? "-")/\(edges.rawValue)") { await updateOverlay() }
        }
    }

    private var masksMenu: some View {
        Menu {
            Picker("Mask", selection: $maskGroup) {
                Text("None").tag(SceneGroup?.none)
                ForEach(SceneGroup.allCases) { Text($0.rawValue.capitalized).tag(SceneGroup?.some($0)) }
            }
            Picker("Edges", selection: $edges) {
                ForEach(SceneMaskOverlay.Edges.allCases) { Text($0.rawValue).tag($0) }
            }
        } label: {
            Label("Masks", systemImage: maskGroup == nil ? "circle.dashed" : "circle.dashed.inset.filled")
        }
    }

    private func updateOverlay() async {
        guard let group = maskGroup, let url = shot?.previewURL else {
            overlay = nil
            return
        }
        working = true
        let result = await SceneMaskOverlay.render(previewURL: url, group: group, edges: edges)
        working = false
        guard !Task.isCancelled else { return }
        overlay = result
        log(result?.log ?? "Scene masks \(shot?.id ?? "?"): failed")
    }
}
