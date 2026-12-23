import CoreGraphics
import CoreImage
import Foundation

/// What's known about one open photo, measured once and shared by the tools that need it: the
/// preview decode, the tone analysis, Vision's people and subject, the face models, the scene
/// model, the light and content classes, the Masks tool's masks and Auto's prepared scene.
///
/// Everything is read from one decode at fixed settings (`settings`: Neutral, as shot, the base
/// exposure and noise reduction), at `EditAnalysis.decodeLongEdge`, so it doesn't move while
/// sliders are dragged. What the models see (the picture, faces, people, subject, scene, classes,
/// masks) comes from the photo's reference decode (`ReferenceDecode`) whatever the edit: when
/// `settings` decode otherwise (an old edit's base exposure, the edit's own noise reduction), a
/// second reading at the reference settings measures those. Each piece is measured on first request, on the caller's thread; a
/// second caller waits for the first rather than measure again. `prime` measures pieces ahead of
/// need, side by side.
public final class PhotoReading: @unchecked Sendable {
    /// The pieces `prime` can measure ahead.
    public enum Piece: CaseIterable, Sendable {
        case decoded, analysis, faces, people, subject, scene, classes, masks, autoScene
    }

    public let source: EditRenderer.Source
    /// What's decoded: `EditSettings.measuring` (lens vignetting corrected) with the base
    /// exposure and noise reduction.
    public let settings: EditSettings

    /// At the reference settings, when `settings` decode otherwise: the models' pieces come from it.
    private let referenceReading: PhotoReading?

    /// `noise`: the photo's tuned noise reduction unless given (`EditSettings.Noise?`).
    /// `removals`: an edit's, put in the decodes (the reference one too), for masks measured
    /// after them (`EditMasks.measure`).
    public init(_ source: EditRenderer.Source, baseExposure: Double, noise: EditSettings.Noise?? = nil,
                removals: [Removal] = []) {
        self.source = source
        var s = EditSettings.measuring(source)
        s.baseExposure = baseExposure
        s.noise = noise ?? source.tunedNoise
        s.removals = removals
        settings = s
        let referenceSettings = ReferenceDecode.settings(for: source, removals: removals)
        referenceReading = s.sameDecode(as: referenceSettings)
            ? nil : PhotoReading(source, baseExposure: referenceSettings.baseExposure, noise: .some(referenceSettings.noise),
                                 removals: removals)
    }

    /// A reading at the photo's reference decode, whose pieces don't depend on any edit (but
    /// `removals`, when given).
    public convenience init(reference source: EditRenderer.Source, removals: [Removal] = []) {
        let s = ReferenceDecode.settings(for: source)
        self.init(source, baseExposure: s.baseExposure, noise: .some(s.noise), removals: removals)
    }

    // MARK: Pieces

    /// The decode, held in memory (linear half floats), at `EditAnalysis.decodeLongEdge`.
    public var decoded: CIImage {
        get throws { try _decoded.get { try timed(.decoded) { [self] in
            AutoAdjust.Scene.held(try EditRenderer.decode(source, settings: settings,
                                                         scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge)))
        } } }
    }

    /// The photo's reference decode (`ReferenceDecode`), held: this reading's, or its second
    /// reading's when this one decodes otherwise. What masks are baked over (`EditMasks.baking`).
    public var referenceDecoded: CIImage {
        get throws { try (referenceReading ?? self).decoded }
    }

    /// The decode at Auto's trial size (`AutoAdjust.Scene.trialDecode`), held: Auto's picture and
    /// the classes' are made from it.
    var trial: CIImage {
        get throws { try _trial.get { [self] in AutoAdjust.Scene.trialDecode(try decoded) } }
    }

    /// The reference decode as an 8-bit sRGB picture, for Vision and the models.
    public var picture: CGImage {
        get throws {
            if let referenceReading { return try referenceReading.picture }
            return try _picture.get { [self] in
                let d = try decoded
                guard let cg = EditRenderer.context.createCGImage(d, from: d.extent, format: .RGBA8, colorSpace: SRGB.space)
                else { throw EditRenderer.RenderError.cannotDecode(source.url.lastPathComponent) }
                return cg
            }
        }
    }

    public var analysis: EditAnalysis {
        get throws { try _analysis.get { try timed(.analysis) { [self] in
            EditAnalysis.analyze(decoded: try decoded, settings: settings, skipsDetail: source.analysisSkipsDetail)
        } } }
    }

    /// Each face's parts, skin on the face only (what Auto was fitted on); nil without faces.
    public var faces: FaceParts? { if let r = referenceReading { return r.faces }; return _faces.get { timed(.faces) { [self] in (try? picture).flatMap { try? FaceParts.measure($0) } } } }

    /// Vision's people (skin not yet refined with the faces); nil without people.
    public var people: PeopleMask? { if let r = referenceReading { return r.people }; return _people.get { timed(.people) { [self] in (try? picture).flatMap { try? PeopleMask.measure($0) } } } }

    /// Vision's foreground subject; nil without one.
    public var subject: SubjectMask? { if let r = referenceReading { return r.subject }; return _subject.get { timed(.subject) { [self] in (try? picture).flatMap { try? SubjectMask.measure($0) } } } }

    /// The scene model's regions, or why there are none.
    public var scene: (mask: SceneMask?, error: String?) {
        if let r = referenceReading { return r.scene }
        return _scene.get { timed(.scene) { [self] in
            guard let cg = try? picture else { return (nil, "The photo didn't decode") }
            // The model sees the RAW as a finished photo; tones come from the fixed decode.
            let t0 = Date()
            let input = SceneModelInput.make(source, patches: settings.renderedPatches)
            sceneInputSeconds = Date().timeIntervalSince(t0)
            if input == nil {
                // The linear decode reads dark and flat to the model: worse masks, so say so.
                sceneInputFellBack = true
                StockLibrary.log.error("Scene model input didn't render; running on the fixed decode instead")
            }
            do { return (try SceneMask.measure(input ?? cg, tones: cg), nil) }
            catch { return (nil, error.localizedDescription) }
        } }
    }

    /// The light the photo was taken in and its content (`SceneClassifier`), each class weighted
    /// by confidence; empty without the models. Read from the photo as it opens (the decode at
    /// Auto's trial size, as shot, nothing applied: what the light classifier was tested on).
    public var classes: [AutoAdjust.SceneClass: Double] {
        if let r = referenceReading { return r.classes }
        return _classes.get { timed(.classes) { [self] in
            guard let small = try? trial, let analysis = try? analysis else { return [:] }
            var plain = AutoAdjust.Values()
            (plain.temperature, plain.tint) = (settings.temperature, settings.tint)
            let opened = AutoAdjust.Scene.picture(small, base: settings, source: source, analysis: analysis, plain)
            return EditRenderer.context.createCGImage(opened, from: small.extent.integral, format: .RGBA8, colorSpace: SRGB.space)
                .map(SceneClassifier.classify) ?? [:]
        } }
    }

    /// The Masks tool's masks: people with skin exact on faces, the face parts' skin widened to
    /// heads and necks, the subject, the scene and the classes.
    public var masks: EditMasks {
        get throws {
            if let referenceReading { return try referenceReading.masks }
            return try _masks.get { try timed(.masks) { [self] in
                let cg = try picture
                prime([.people, .faces, .subject, .scene, .classes])
                return assembleMasks(picture: cg, scene: true, faces: true, subject: true)
            } }
        }
    }

    /// The masks in hand: the photo's saved ones (`use(savedMasks:)`), or measured; nil before.
    public var masksInHand: EditMasks? { (referenceReading ?? self)._masks.value }

    /// Whether the photo has people or faces, measured ahead of the other masks (and kept for
    /// them) unless the masks are in hand. Blocking; gives way to interactive renders. Only
    /// what `prime` measured is read: false for what it skipped (cancelled).
    public var hasPeople: Bool {
        if let masks = masksInHand { return masks.hasPeople }
        prime([.people, .faces], yielding: true)
        if let masks = masksInHand { return masks.hasPeople }
        let reading = referenceReading ?? self
        return (reading._people.value ?? nil) != nil || (reading._faces.value ?? nil) != nil
    }

    /// Gives the reading the photo's saved masks (`PhotoMeasurements`), so `masks` returns them
    /// instead of measuring. False if masks were already measured, or are being.
    @discardableResult
    public func use(savedMasks masks: EditMasks) -> Bool {
        if let referenceReading { return referenceReading.use(savedMasks: masks) }
        return _masks.provide(masks)
    }

    /// Auto from `settings` on this reading: its scene, solved to Auto's targets for its scene's
    /// classes. The region recipe follows once the masks are in (`Result.withRegions`).
    /// Blocking. Both editors and a paste (`PasteReading`) run Auto through here.
    public func solveAuto(from settings: EditSettings, progress: AutoAdjust.Progress? = nil) throws -> AutoAdjust.Result {
        let scene = try autoScene
        return scene.solve(targets: AutoTuning.targets.adjusted(for: scene.classes), settings: settings, progress: progress)
    }

    /// Auto's prepared photo (`AutoAdjust.Scene`), from this reading's decode, analysis, faces
    /// and subject.
    public var autoScene: AutoAdjust.Scene {
        get throws { try _autoScene.get { try timed(.autoScene) { [self] in try AutoAdjust.Scene(self) } } }
    }

    /// Masks from the pieces asked for (measuring any not yet measured, one at a time).
    func assembleMasks(picture cg: CGImage, scene wantsScene: Bool, faces wantsFaces: Bool,
                       subject wantsSubject: Bool) -> EditMasks {
        var people = self.people, faces = wantsFaces ? self.faces : nil
        if let p = people, let f = faces {
            let refined = p.refiningSkin(with: f, picture: cg)
            people = refined.people
            if let head = refined.headSkin { faces = f.with(skin: head) }
        }
        let scene: (mask: SceneMask?, error: String?) = wantsScene ? self.scene : (nil, nil)
        var split: PeopleSplit?
        if let p = people, let f = faces, let found = p.found {
            split = PeopleSplit.measure(picture: cg, person: p.person, faces: f, found: found)
        }
        // What Vision found is only for the split: not kept with the masks.
        people?.found = nil
        var masks = EditMasks(people: people, scene: scene.mask, sceneError: scene.error,
                              subject: wantsSubject ? subject : nil, faces: faces, split: split)
        // The scene regions' conditions: which light, and whether there's snow (`SkyRange`).
        if wantsScene { masks.classes = classes }
        // Baked once here (docs/MASKS-PLAN.md M4), so no render fits them again, the bright areas
        // matted over a half-size decode made for it. This reading is the reference decode's (the
        // models' pieces come from it).
        if wantsScene, let decoded = try? decoded {
            masks = masks.baking(reference: decoded, source: source, removals: settings.removals)
        }
        masks.timings = timings
        masks.asShot = (source.asShotTemperature, source.asShotTint)
        return masks
    }

    /// `masks` with the people split between the faces (`EditMasks.split`): measured now, from
    /// this reading's reference picture, for masks saved before it was (`PhotoMeasurements` keeps
    /// saved masks until regenerated). As they are when split already, without people or faces, or
    /// when they weren't measured from this picture. Blocking.
    public func measuringSplit(_ masks: EditMasks) -> EditMasks {
        guard masks.lacksSplit, let people = masks.people, let faces = masks.faces,
              let cg = try? picture, people.person.extent == CGRect(x: 0, y: 0, width: cg.width, height: cg.height)
        else { return masks }
        let found = PeopleFound.find(in: cg, faces: faces.faces.map(\.bounds))
        var out = masks
        out.split = PeopleSplit.measure(picture: cg, person: people.person, faces: faces, found: found)
        return out
    }

    // MARK: Priming

    /// Measures `pieces` side by side (any already measured cost nothing; people and the scene
    /// none once the masks are in hand, `use(savedMasks:)`) and returns when they're done. Pieces not started when `cancel()` is called are skipped.
    ///
    /// `yielding`: background work that gives way to interactive renders (`EnginePriority`):
    /// each piece waits for them before it starts, and so does each Vision request inside it.
    /// Called from background work (a piece measuring the pieces it needs), it yields too.
    public func prime(_ pieces: [Piece], yielding: Bool = false) {
        let yielding = yielding || EnginePriority.isBackground
        DispatchQueue.concurrentPerform(iterations: pieces.count) { i in
            guard yielding else { return measure(pieces[i]) }
            EnginePriority.background {
                EnginePriority.yield()
                measure(pieces[i])
            }
        }
    }

    private func measure(_ piece: Piece) {
        guard !isCancelled else { return }
        switch piece {
        case .decoded: _ = try? decoded
        case .analysis: _ = try? analysis
        case .faces: _ = faces
        // Only the masks need these: not measured ahead when the photo's saved masks are in hand.
        case .people: if !hasMasks { _ = people }
        case .subject: _ = subject
        case .scene: if !hasMasks { _ = scene }
        case .classes: _ = classes
        case .masks: _ = try? masks
        case .autoScene: _ = try? autoScene
        }
    }

    /// Roughly what the reading holds in memory, in bytes: its decode (half float) and its
    /// 8-bit picture, once made. The masks and the rest are small beside them.
    public var heldBytes: Int {
        var bytes = 0
        if let d = _decoded.value { bytes += Int(d.extent.width) * Int(d.extent.height) * 8 }
        if let p = _picture.value { bytes += p.bytesPerRow * p.height }
        if let t = _trial.value { bytes += Int(t.extent.width) * Int(t.extent.height) * 8 }
        return bytes + (referenceReading?.heldBytes ?? 0)
    }

    /// Stops `prime` starting more (what's under way finishes).
    public func cancel() {
        lock.withLock { cancelled = true }
        referenceReading?.cancel()
    }

    private var isCancelled: Bool { lock.withLock { cancelled } }

    /// Whether the masks are in hand (measured, or saved ones given).
    private var hasMasks: Bool { (referenceReading ?? self)._masks.value != nil }

    /// How long each piece took, for logs ("decoded 0.21 s, faces 0.40 s, …").
    public var timings: String {
        let (t, input, fellBack) = lock.withLock { (seconds, _sceneInputSeconds, _sceneInputFellBack) }
        var line = Piece.allCases.compactMap { p in t[p].map { String(format: "%@ %.2f s", "\(p)", $0) } }
            .joined(separator: ", ")
        if t[.scene] != nil {
            line += String(format: " (scene input %.2f s%@)", input, fellBack ? ", fell back to the fixed decode" : "")
        }
        if let r = referenceReading?.timings, !r.isEmpty { line += (line.isEmpty ? "" : "; ") + "reference decode: " + r }
        return line
    }

    // MARK: Storage

    private let lock = NSLock()
    private var cancelled = false
    private var seconds: [Piece: Double] = [:]
    private var sceneInputSeconds: Double {
        get { lock.withLock { _sceneInputSeconds } }
        set { lock.withLock { _sceneInputSeconds = newValue } }
    }
    private var sceneInputFellBack: Bool {
        get { lock.withLock { _sceneInputFellBack } }
        set { lock.withLock { _sceneInputFellBack = newValue } }
    }
    private var _sceneInputSeconds = 0.0
    private var _sceneInputFellBack = false

    private let _decoded = Once<CIImage>(), _trial = Once<CIImage>(), _picture = Once<CGImage>(), _analysis = Once<EditAnalysis>()
    private let _faces = Once<FaceParts?>(), _people = Once<PeopleMask?>(), _subject = Once<SubjectMask?>()
    private let _scene = Once<(mask: SceneMask?, error: String?)>()
    private let _classes = Once<[AutoAdjust.SceneClass: Double]>()
    private let _masks = Once<EditMasks>(), _autoScene = Once<AutoAdjust.Scene>()

    private func timed<T>(_ piece: Piece, _ work: () throws -> T) rethrows -> T {
        let t0 = Date()
        defer { let s = Date().timeIntervalSince(t0); lock.withLock { seconds[piece] = s } }
        return try work()
    }
}

/// A value worked out once, by whichever thread asks first; later askers wait for it. A
/// thrown error is kept too (asking again throws it again).
final class Once<T>: @unchecked Sendable {
    private let condition = NSCondition()
    private var result: Result<T, Error>?
    private var running = false

    func get(_ make: () throws -> T) throws -> T {
        condition.lock()
        while running { condition.wait() }
        if let result {
            condition.unlock()
            return try result.get()
        }
        running = true
        condition.unlock()
        let made = Result { try make() }
        condition.lock()
        result = made
        running = false
        condition.broadcast()
        condition.unlock()
        return try made.get()
    }

    func get(_ make: () -> T) -> T {
        // Can't throw: `make` doesn't.
        try! get { () throws -> T in make() }
    }

    /// Sets the value unless it's worked out or being worked out. True if set.
    func provide(_ value: T) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard result == nil, !running else { return false }
        result = .success(value)
        return true
    }

    /// The value, if worked out (without waiting or working it out).
    var value: T? {
        condition.lock()
        defer { condition.unlock() }
        return try? result?.get()
    }
}
