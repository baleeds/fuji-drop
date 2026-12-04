import CoreImage
import FujiDropKit
import ImageIO
import Metal
import MetalKit
import SwiftUI
import UniformTypeIdentifiers

/// Render spike (docs/render-spike.md): the editor's picture drawn straight into a Metal layer,
/// only the part on screen, at the resolution the screen needs. Decodes are held on the GPU at
/// full, ½, ¼ and ⅛ size; each frame takes the nearest one above what's needed and resamples it
/// to exactly that before the finish. While a slider drags or a gesture moves: half the
/// resolution and the interactive shortcuts; when it stops, exact. Frames are built and
/// submitted on their own queue (never the main thread), one in flight, always from the latest
/// state. Every frame is timed (on screen, and in Documents/render-proto.txt).
@MainActor
final class RenderPrototype: ObservableObject {
    /// What one frame draws: taken on the main thread, rendered on the render queue.
    struct State: Sendable {
        var zoom: CGFloat
        var center: CGPoint
        var clarity: Double
        var interactive: Bool
        var size: CGSize
    }

    struct Frame: Sendable {
        let cpu: Double, gpu: Double, scale: Double, level: Double, pixels: Int, interactive: Bool, zoom: CGFloat
        /// The command buffer's error, if the GPU reported one.
        let error: String?
        /// Average brightness (0…1) of what was written into the drawable, read back.
        var written: Double = .nan
    }

    /// The readout: its own object, updated at most four times a second.
    final class Stats: ObservableObject {
        @Published var status = "Loading…"
        @Published var line = ""
        @Published var summary = ""
    }

    let stats = Stats()
    var clarity = 0.3 { didSet { changed() } }
    /// A slider is moving or a gesture is under way.
    var interacting = false { didSet { if interacting != oldValue { changed() } } }
    /// 1 = fit; the visible centre in the picture (0…1, top-left origin).
    var zoom: CGFloat = 1 { didSet { changed() } }
    var center = CGPoint(x: 0.5, y: 0.5) { didSet { changed() } }
    var drawableSize: CGSize = .zero {
        didSet {
            write(String(format: "drawable %.0f×%.0f", drawableSize.width, drawableSize.height))
            changed()
        }
    }

    nonisolated let device = MTLCreateSystemDefaultDevice()!
    private let renderer: Renderer
    private var layer: CAMetalLayer?
    /// Frames submitted and not yet finished on the GPU: up to two, so the next is prepared
    /// while the GPU draws the last.
    private var inFlight = 0
    private var dirty = false
    private var frames: [Frame] = []
    private var lastStats = Date.distantPast
    private let log = RenderPrototype.logFile()
    /// The picture's finished size at full resolution, once loaded.
    private(set) var pictureSize: CGSize?

    init() { renderer = Renderer(device: device) }

    func attach(_ layer: CAMetalLayer) { self.layer = layer }

    func load() {
        let docs = URL.documentsDirectory
        let raws = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []
        guard let raw = raws.first(where: { $0.pathExtension.uppercased() == "RAF" }) else { stats.status = "No RAF in Documents"; return }
        let renderer = self.renderer
        Task.detached(priority: .userInitiated) {
            do {
                let t0 = Date()
                let size = try renderer.load(raw)
                let loaded = Date().timeIntervalSince(t0)
                await MainActor.run {
                    self.pictureSize = size
                    self.stats.status = String(format: "%@ ready in %.1f s%@", raw.lastPathComponent, loaded,
                                               ProcessInfo.processInfo.arguments.contains("-cgHeld") ? " (images)" : " (textures)")
                    self.write(self.stats.status)
                    self.changed()
                    if ProcessInfo.processInfo.arguments.contains("-blackTest") {
                        let size = self.drawableSize.width > 0 ? self.drawableSize : CGSize(width: 1179, height: 1878)
                        self.stats.status = "Black-frame test running…"
                        DispatchQueue.global(qos: .userInitiated).async {
                            var lines: [String] = []
                            renderer.blackTest(size: size, layer: self.layer) { lines.append($0) }
                            DispatchQueue.main.async {
                                lines.forEach(self.write)
                                self.write("BLACKTEST done")
                                self.stats.status = "Black-frame test done"
                            }
                        }
                    }
                }
            } catch {
                await MainActor.run { self.stats.status = "Failed: \(error.localizedDescription)" }
            }
        }
    }

    /// Draws the latest state: now, or after the frame in flight.
    func changed() {
        guard pictureSize != nil, let layer, drawableSize.width > 0 else { return }
        if inFlight >= 2 { dirty = true; return }
        inFlight += 1
        let state = State(zoom: zoom, center: center, clarity: clarity, interactive: interacting, size: drawableSize)
        renderer.render(state, into: layer) { [weak self] frame in
            Task { @MainActor in
                guard let self else { return }
                self.inFlight -= 1
                if let frame { self.record(frame) }
                if self.dirty { self.dirty = false; self.changed() }
            }
        }
    }

    /// View points moved → change in the visible centre (picture units), at this zoom.
    func panScale(viewSize: CGSize) -> CGSize {
        guard let p = pictureSize, viewSize.width > 0 else { return CGSize(width: 1, height: 1) }
        let fit = min(viewSize.width / p.width, viewSize.height / p.height)
        return CGSize(width: p.width * fit * zoom, height: p.height * fit * zoom)
    }

    private func record(_ frame: Frame) {
        frames.append(frame)
        write(String(format: "%@ cpu %.1f gpu %.1f scale %.3f level %.3f %.2f MP zoom %.2f%@", frame.interactive ? "interactive" : "exact",
                     frame.cpu, frame.gpu, frame.scale, frame.level, Double(frame.pixels) / 1e6, frame.zoom,
                     frame.error.map { " GPU ERROR \($0)" } ?? "") + String(format: " written %.3f", frame.written))
        guard Date().timeIntervalSince(lastStats) > 0.25 || !frame.interactive else { return }
        lastStats = Date()
        stats.line = String(format: "%@ · GPU %.1f ms · CPU %.1f ms · ×%.3f · %.2f MP", frame.interactive ? "interactive" : "exact",
                            frame.gpu, frame.cpu, frame.scale, Double(frame.pixels) / 1e6)
        let moving = frames.filter(\.interactive).suffix(60).map(\.gpu).sorted()
        let still = frames.filter { !$0.interactive }.suffix(20).map(\.gpu).sorted()
        stats.summary = String(format: "moving: median %.1f ms (%d) · still: median %.1f ms (%d)",
                               moving.isEmpty ? 0 : moving[moving.count / 2], moving.count,
                               still.isEmpty ? 0 : still[still.count / 2], still.count)
    }

    private func write(_ line: String) {
        log?.write(Data((line + "\n").utf8))
    }

    private static func logFile() -> FileHandle? {
        for old in (try? FileManager.default.contentsOfDirectory(at: URL.documentsDirectory, includingPropertiesForKeys: nil)) ?? []
        where old.lastPathComponent.hasPrefix("snap-") || old.lastPathComponent.hasPrefix("dark-") { try? FileManager.default.removeItem(at: old) }
        let url = URL.documentsDirectory.appendingPathComponent("render-proto.txt")
        try? FileManager.default.removeItem(at: url)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        return try? FileHandle(forWritingTo: url)
    }

    /// Holds the decodes and renders frames, on its own queue.
    final class Renderer: @unchecked Sendable {
        private let device: MTLDevice
        private let queue: MTLCommandQueue
        /// Core Image on the same command queue the frames are submitted to: every pass of a frame
        /// (intermediates included) is ordered before its present. (On the shared context, its
        /// own queue could still be writing an intermediate when the frame's last pass read it:
        /// dimmed or black frames.)
        private let context: CIContext
        private let work = DispatchQueue(label: "RenderPrototype", qos: .userInteractive)
        private var source: EditRenderer.Source?
        private var analysis: EditAnalysis?
        private var base = EditSettings()
        /// Largest first: (scale of the full-resolution photo, image).
        private var levels: [(scale: Double, image: CIImage)] = []

        init(device: MTLDevice) {
            self.device = device
            queue = device.makeCommandQueue()!
            // 1 GB for Core Image's intermediates (iOS default 256 MB): Apple's advice for
            // interactive RAW editing (WWDC26 305), and a suspect for the black frames.
            context = CIContext(mtlCommandQueue: queue, options: [.cacheIntermediates: false, .workingFormat: CIFormat.RGBAh,
                                                                  .memoryTarget: 1_000_000_000])
        }

        /// Decodes and holds the photo; returns its finished size. Blocking.
        func load(_ raw: URL) throws -> CGSize {
            let source = try EditRenderer.Source(url: raw)
            var s = EditSettings.unedited(source)
            if s.needsBaseExposure { s.baseExposure = source.filmBaseExposure; s.needsBaseExposure = false }
            s.texture = 0.3; s.sharpening = 0.3
            s.highlights = -0.4; s.shadows = 0.3; s.dehaze = 0.3
            s.halation = 0.4; s.grain = 0.3; s.vignette = -0.2
            let analysis = try EditAnalysis.analyze(source, settings: s)
            let full = try EditRenderer.decode(source, settings: s, scale: 1)
            var levels: [(Double, CIImage)] = []
            // `-cgHeld`: held as ordinary images (CGImage, half float), as Keepers' editor holds its
            // decode, instead of GPU textures. (Black-frame test: the editor never goes black.)
            let cgHeld = ProcessInfo.processInfo.arguments.contains("-cgHeld")
            for scale in [1.0, 0.5, 0.25, 0.125] {
                let image = scale < 1
                    ? full.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
                    : full
                let e = image.extent.integral
                if cgHeld {
                    if let cg = context.createCGImage(image, from: e, format: .RGBAh, colorSpace: EditRenderer.linearSRGB) {
                        levels.append((scale, CIImage(cgImage: cg)))
                    }
                    continue
                }
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: Int(e.width), height: Int(e.height), mipmapped: false)
                d.usage = [.renderTarget, .shaderRead, .shaderWrite]
                d.storageMode = .private
                guard let texture = device.makeTexture(descriptor: d), let buffer = queue.makeCommandBuffer() else { continue }
                let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: buffer)
                destination.colorSpace = EditRenderer.linearSRGB
                try context.startTask(toRender: image.transformed(by: .init(translationX: -e.minX, y: -e.minY)), to: destination)
                buffer.commit()
                buffer.waitUntilCompleted()
                if let held = CIImage(mtlTexture: texture, options: [.colorSpace: EditRenderer.linearSRGB]) {
                    levels.append((scale, held))
                }
            }
            work.sync {
                self.source = source
                self.analysis = analysis
                self.base = s
                self.levels = levels
            }
            return s.finishedSize(of: source.size)
        }

        /// Renders `state` into the layer's next drawable, off the main thread; `done` gets the
        /// frame's timing once the GPU finishes (nil if nothing was drawn).
        func render(_ state: State, into layer: CAMetalLayer, done: @escaping @Sendable (Frame?) -> Void) {
            work.async { [self] in
                if !draw(state, layer: layer, done: done) { done(nil) }
            }
        }

        private var snapshots = 0
        /// Core Image's frames, three in turn, copied into the drawable once finished.
        private var frameTextures: [MTLTexture] = []
        private var nextFrame = 0

        private func nextFrameTexture(size: CGSize, format: MTLPixelFormat) -> MTLTexture? {
            if frameTextures.first.map({ $0.width != Int(size.width) || $0.height != Int(size.height) || $0.pixelFormat != format }) ?? true {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: Int(size.width), height: Int(size.height), mipmapped: false)
                d.usage = [.renderTarget, .shaderWrite, .shaderRead]
                d.storageMode = .private
                frameTextures = (0..<3).compactMap { _ in device.makeTexture(descriptor: d) }
            }
            guard !frameTextures.isEmpty else { return nil }
            nextFrame = (nextFrame + 1) % frameTextures.count
            return frameTextures[nextFrame]
        }
        private var lastWritten: Double?
        private var darkSnapshots = 0

        /// Mean brightness of the middle of `texture` (a drawable that Core Image wrote into).
        private func average(_ texture: MTLTexture, size: CGSize) -> Double {
            guard let image = CIImage(mtlTexture: texture, options: [.colorSpace: EditRenderer.displayP3]) else { return .nan }
            let middle = CGRect(x: size.width * 0.25, y: size.height * 0.25, width: size.width * 0.5, height: size.height * 0.5)
            let mean = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: middle)])
            var px = [Float](repeating: 0, count: 4)
            context.render(mean, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf,
                           colorSpace: EditRenderer.displayP3)
            return Double(px[0] + px[1] + px[2]) / 3
        }

        /// A drawable much darker than the frame before: saved as Documents/dark-N.png (the first 8).
        private func darkSnapshot(_ texture: MTLTexture, size: CGSize, written: Double) {
            guard darkSnapshots < 8, let image = CIImage(mtlTexture: texture, options: [.colorSpace: EditRenderer.displayP3]),
                  let cg = context.createCGImage(image, from: CGRect(origin: .zero, size: size), format: .RGBA8,
                                                 colorSpace: EditRenderer.displayP3) else { return }
            darkSnapshots += 1
            let url = URL.documentsDirectory.appendingPathComponent(String(format: "dark-%02d-%.3f.png", darkSnapshots, written))
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, cg, nil)
            CGImageDestinationFinalize(dest)
        }

        /// Saves `image` as Documents/snap-N-zoomX.png (the first 12).
        private func snapshot(_ image: CIImage, size: CGSize, zoom: CGFloat) {
            guard snapshots < 12, let cg = context.createCGImage(image, from: CGRect(origin: .zero, size: size), format: .RGBA8,
                                                                 colorSpace: EditRenderer.displayP3) else { return }
            snapshots += 1
            let url = URL.documentsDirectory.appendingPathComponent(String(format: "snap-%02d-zoom%.1f.png", snapshots, zoom))
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, cg, nil)
            CGImageDestinationFinalize(dest)
        }

        /// The black-frame test: the zoomed interactive frame that came out black, rendered 20 times
        /// off screen under each variant; logs how many were black. Blocking.
        func blackTest(size: CGSize, layer: CAMetalLayer?, log: (String) -> Void) {
            guard let source, !levels.isEmpty else { return log("not loaded") }
            var s = base
            s.clarity = 0.3
            let full = s.finishedSize(of: source.size)
            let fit = min(size.width / full.width, size.height / full.height)
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: Int(size.width), height: Int(size.height), mipmapped: false)
            d.usage = [.renderTarget, .shaderWrite, .shaderRead]
            d.storageMode = .private
            guard let target = device.makeTexture(descriptor: d) else { return }
            // The fitted view, where black reproduced: the edit with one feature removed at a time.
            let cases: [(String, (inout EditSettings) -> Void, Bool)] = [
                ("full edit", { _ in }, true),
                ("no Halation", { $0.halation = 0 }, true),
                ("no Grain", { $0.grain = 0 }, true),
                ("no Highlights/Shadows", { $0.highlights = 0; $0.shadows = 0 }, true),
                ("no Dehaze", { $0.dehaze = 0 }, true),
                ("no Texture/Clarity/Sharpening", { $0.texture = 0; $0.clarity = 0; $0.sharpening = 0 }, true),
                ("no Vignette", { $0.vignette = 0 }, true),
                ("full edit, no resample", { _ in }, false),
                ("Standard only (no edits)", { v in
                    let (b, e) = (v.baseExposure, v.needsBaseExposure)
                    v = EditSettings(); v.baseExposure = b; v.needsBaseExposure = e }, true),
            ]
            let shown = CGSize(width: full.width * fit, height: full.height * fit)
            let onScreen = CGRect(x: (size.width - shown.width) / 2, y: (size.height - shown.height) / 2, width: shown.width, height: shown.height)
            let wanted = Double(shown.width / full.width) * 0.5
            let level = levels.last(where: { $0.scale >= wanted * 0.999 }) ?? levels[0]
            let ratio = wanted / level.scale
            for (label, change, resample) in cases {
                var black = 0, values: [Double] = []
                let picture = resample && ratio < 0.97
                    ? level.image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: ratio, kCIInputAspectRatioKey: 1])
                    : level.image
                for i in 0..<40 {
                    var v = s
                    change(&v)
                    v.contrast += Double(i) * 0.001
                    let finished = EditRenderer.interactive {
                        EditRenderer.finish(picture, settings: v, analysis: self.analysis, noiseISO: source.noiseISO)
                    }
                    let e = finished.extent
                    let k = onScreen.width / e.width
                    let placed = finished
                        .transformed(by: CGAffineTransform(scaleX: k, y: k))
                        .transformed(by: CGAffineTransform(translationX: onScreen.minX, y: size.height - onScreen.maxY))
                        .composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size)))
                    let destination = CIRenderDestination(mtlTexture: target, commandBuffer: nil)
                    destination.colorSpace = EditRenderer.displayP3
                    destination.alphaMode = .none
                    if let task = try? context.startTask(toRender: placed, to: destination) { _ = try? task.waitUntilCompleted() }
                    let mean = average(target, size: size)
                    values.append(mean)
                    if mean < 0.05 { black += 1 }
                }
                log(String(format: "BLACKTEST %@ (level %.3f, ratio %.3f): %d of 40 black; brightness %.3f…%.3f", label,
                           level.scale, ratio, black, values.min() ?? .nan, values.max() ?? .nan))
            }
        }

        /// False if nothing was submitted (then `done` isn't called).
        private func draw(_ state: State, layer: CAMetalLayer, done: @escaping @Sendable (Frame?) -> Void) -> Bool {
            guard let source, !levels.isEmpty, let drawable = layer.nextDrawable() else { return false }
            let t0 = Date()
            var s = base
            s.clarity = state.clarity
            let size = state.size
            let full = s.finishedSize(of: source.size)
            // The picture fitted to the view, then zoomed about `center` (view pixels, top-left origin).
            let fit = min(size.width / full.width, size.height / full.height)
            let shown = CGSize(width: full.width * fit * state.zoom, height: full.height * fit * state.zoom)
            let origin = CGPoint(x: size.width / 2 - state.center.x * shown.width, y: size.height / 2 - state.center.y * shown.height)
            let onScreen = CGRect(origin: origin, size: shown).intersection(CGRect(origin: .zero, size: size))
            guard !onScreen.isEmpty else { return false }
            let visible = CGRect(x: (onScreen.minX - origin.x) / shown.width, y: (onScreen.minY - origin.y) / shown.height,
                                 width: onScreen.width / shown.width, height: onScreen.height / shown.height)
            // Exactly the pixels the screen needs (half while interacting): the nearest held size
            // above, resampled down to it.
            let wanted = min(1, Double(shown.width / full.width) * (state.interactive ? 0.5 : 1))
            let level = levels.last(where: { $0.scale >= wanted * 0.999 }) ?? levels[0]
            let ratio = wanted / level.scale
            let picture = ratio < 0.97
                ? level.image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: ratio, kCIInputAspectRatioKey: 1])
                : level.image
            let build = { EditRenderer.finish(picture, settings: s, analysis: self.analysis, noiseISO: source.noiseISO) }
            let finished = state.interactive ? EditRenderer.interactive(build) : build()
            let e = finished.extent
            let px = visible.denormalized(in: e).intersection(e)
            let k = onScreen.width / px.width
            let placed = finished.cropped(to: px)
                .transformed(by: CGAffineTransform(translationX: -px.minX, y: -px.minY))
                .transformed(by: CGAffineTransform(scaleX: k, y: k))
                .transformed(by: CGAffineTransform(translationX: onScreen.minX, y: size.height - onScreen.maxY))
                .composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size)))
            // Apple's pattern (WWDC20 10008): Core Image renders straight into the drawable (it
            // handles the flip), on its own command buffers on our queue; the drawable is presented
            // in a separate command buffer committed after, on the same queue, so it follows the
            // frame's work without waiting for it here.
            let destination = CIRenderDestination(width: Int(size.width), height: Int(size.height), pixelFormat: layer.pixelFormat,
                                                  commandBuffer: nil) { drawable.texture }
            destination.colorSpace = EditRenderer.displayP3
            destination.alphaMode = .none
            guard (try? context.startTask(toRender: placed, to: destination)) != nil else { return false }
            let cpu = Date().timeIntervalSince(t0) * 1000
            guard let buffer = queue.makeCommandBuffer() else { return false }
            buffer.present(drawable)
            let submitted = Date()
            let base = Frame(cpu: cpu, gpu: 0, scale: wanted, level: level.scale, pixels: Int(px.width * px.height),
                             interactive: state.interactive, zoom: state.zoom, error: nil)
            buffer.addCompletedHandler { buffer in
                // From submit to presented: the frame's GPU work plus the present.
                var frame = Frame(cpu: base.cpu, gpu: Date().timeIntervalSince(submitted) * 1000, scale: base.scale,
                                  level: base.level, pixels: base.pixels, interactive: base.interactive, zoom: base.zoom,
                                  error: buffer.status == .error ? "\(buffer.error.map { "\($0)" } ?? "unknown")" : nil)
                frame.written = .nan
                done(frame)
            }
            buffer.commit()
            return true
        }
    }
}

/// A Metal layer for the prototype to draw into, reporting its drawable size.
struct PrototypeMetalView: UIViewRepresentable {
    let model: RenderPrototype

    final class LayerView: UIView {
        override class var layerClass: AnyClass { CAMetalLayer.self }
        var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
        var onSize: ((CGSize) -> Void)?
        override func layoutSubviews() {
            super.layoutSubviews()
            let scale = window?.screen.scale ?? 3
            metalLayer.contentsScale = scale
            let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
            if metalLayer.drawableSize != size {
                metalLayer.drawableSize = size
                onSize?(size)
            }
        }
    }

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.backgroundColor = .black
        let layer = view.metalLayer
        layer.device = model.device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false   // Core Image writes into the drawable
        layer.colorspace = EditRenderer.displayP3
        layer.isOpaque = true
        layer.maximumDrawableCount = 3
        model.attach(layer)
        view.onSize = { [model] size in MainActor.assumeIsolated { model.drawableSize = size } }
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {}
}

struct RenderPrototypeView: View {
    @StateObject private var model = RenderPrototype()
    @Environment(\.dismiss) private var dismiss
    @State private var clarity = 0.3
    @State private var sliding = false
    @State private var pinchStart: CGFloat?
    @State private var panStart: CGPoint?
    // Reset by SwiftUI when a gesture ends *or is cancelled* (onEnded isn't called for a
    // cancelled one, which left the prototype stuck at half resolution).
    @GestureState private var pinching = false
    @GestureState private var panning = false

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                PrototypeMetalView(model: model)
                    .gesture(SimultaneousGesture(magnify, pan(in: geo.size)))
                    .onTapGesture(count: 2) { model.zoom = 1; model.center = CGPoint(x: 0.5, y: 0.5) }
            }
            VStack(alignment: .leading, spacing: 6) {
                StatsView(stats: model.stats) { dismiss() }
                HStack {
                    Text("Clarity")
                    Slider(value: $clarity, in: -1...1) { editing in sliding = editing }
                        .onChange(of: clarity) { model.clarity = clarity }
                }
            }
            .padding()
            .background(.black)
            .foregroundStyle(.white)
        }
        .background(.black)
        .onAppear { model.load() }
        .onChange(of: pinching) { if !pinching { pinchStart = nil } }
        .onChange(of: panning) { if !panning { panStart = nil } }
        .onChange(of: pinching || panning || sliding) { _, now in model.interacting = now }
    }

    private var magnify: some Gesture {
        MagnifyGesture()
            .updating($pinching) { _, state, _ in state = true }
            .onChanged { value in
                if pinchStart == nil { pinchStart = model.zoom }
                model.zoom = min(max((pinchStart ?? 1) * value.magnification, 1), 40)
            }
    }

    private func pan(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .updating($panning) { _, state, _ in state = true }
            .onChanged { value in
                if panStart == nil { panStart = model.center }
                guard let start = panStart else { return }
                // The picture's size on screen in points at this zoom: the finger moves it 1:1.
                let span = model.panScale(viewSize: size)
                model.center = CGPoint(x: min(max(start.x - value.translation.width / span.width, 0), 1),
                                       y: min(max(start.y - value.translation.height / span.height, 0), 1))
            }
    }
}

/// The readout, watched on its own.
private struct StatsView: View {
    @ObservedObject var stats: RenderPrototype.Stats
    let done: () -> Void

    var body: some View {
        // One line each, in a fixed height: the picture's view never resizes as they change.
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(stats.status).lineLimit(1)
                Spacer()
                Button("Done", action: done)
            }
            Text(stats.line).lineLimit(1).monospacedDigit()
            Text(stats.summary).lineLimit(1).monospacedDigit()
        }
        .font(.caption)
        .minimumScaleFactor(0.6)
        .frame(maxWidth: .infinity, minHeight: 64, maxHeight: 64, alignment: .topLeading)
    }
}
