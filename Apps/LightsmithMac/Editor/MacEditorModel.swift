import AppKit
import Combine
import os
import CoreImage
import LightsmithKit
import SwiftUI

/// The Mac editor (docs/DESKTOP-PLAN.md › Editing one photo after another): one library photo's
/// variant at a time, paged with ← → through what the viewer shows. Every change saves itself (no Save step);
/// moving on saves what's left and stores the picture as the variant's preview. The photos either
/// side are loaded ahead (original downloaded, RAW decoded, masks, faces and Auto's scene
/// measured), so paging only renders.
///
/// The engine is the kit's (`PhotoEngine`, `PhotoEngines`, `RenderLoop`), as on the iPhone: the
/// same settings give the same picture on both. The preview is decoded at the size the photo
/// takes on screen; the analysis, masks and Auto come from the iPhone's sizes, so they match it.
@MainActor
final class MacEditorModel: ObservableObject {
    enum Phase: Equatable {
        case idle, loading, ready
        case failed(String)
    }

    typealias Tool = EditTool

    /// What the colour dropper (`pickingColor`) adds: a range, or a point on the Refinery's curve.
    enum ColorPick { case range, curvePoint }

    /// The Refinery's pages (docs/STOCK-REFINERY-PLAN.md): the colour editor's ranges, the balance
    /// wheels with Density, the curves (tone and colour) and the warp mesh.
    enum RefineryPage: String, CaseIterable, Identifiable {
        case stock = "Stock", editor = "Editor", balance = "Balance", tone = "Tone", curves = "Curves", warp = "Warp"
        var id: String { rawValue }
        var systemImage: String {
            switch self {
            case .stock: return "film"
            case .editor: return "eyedropper.halffull"
            case .balance: return "circle.circle"
            case .tone: return "chart.line.uptrend.xyaxis"
            case .curves: return "point.bottomleft.forward.to.point.topright.scurvepath"
            case .warp: return "square.grid.3x3"
            }
        }
    }

    /// The masks of the photo open, found the first time they're needed.
    enum MasksState {
        case unknown, finding
        case found(EditMasks)
        case failed(String)
        var masks: EditMasks? { if case .found(let m) = self { return m } else { return nil } }
        var isFinding: Bool { switch self { case .unknown, .finding: return true; default: return false } }
    }

    /// A line over the picture: a note fades, an error stays until clicked.
    struct Message: Equatable {
        let text: String
        let isError: Bool
    }

    /// What Auto read and set the last time it ran on this photo, for its details popover.
    struct AutoReport {
        let seconds: Double
        let scene: [(name: String, weight: Double)]
        let changes: [AutoAdjust.Change]
        let notes: [String]
        let applied: Bool
    }

    /// The variant changed or was deleted on another device while open here.
    enum Conflict: Equatable {
        case changed(device: String, theirs: EditSettings, theirsAuto: EditSettings?)
        case deleted
    }

    // MARK: State

    let session: LibrarySession
    @Published private(set) var phase = Phase.idle
    /// The photo and variant open.
    @Published private(set) var photo: VariantRef?
    @Published private(set) var name = ""
    @Published private(set) var variantName: String?
    /// Fetching the original from Google Drive (0…1).
    @Published private(set) var downloadProgress: Double?
    @Published private(set) var message: Message?

    @Published var settings = EditSettings() {
        didSet {
            guard settings != oldValue else { return }
            if commitsOnChange { commit() }
            refreshChanges()
            // The scopes' area is a place in the finished picture: re-framed, it's somewhere else.
            if scopeRegion != nil, settings.differs(in: .geometry, from: oldValue) { scopeRegion = nil }
            // The removal selected in Remove's list taken away (⌘Z, Reset, another device): ＋ again.
            if let id = selectedRemoval, !settings.removals.contains(where: { $0.id == id }) { selectedRemoval = nil }
            if settings.maskVersions != loadedMaskVersions || settings.removalMasksKey != loadedRemovals { reloadMasks() }
            if settings.noise != oldValue.noise { fills.noiseChanged() }
            // Lens Blur needs the Subject (`EditSettings.usesMeasuredMasks`), from any tool.
            if settings.usesLensBlur, !oldValue.usesLensBlur { findMasks() }
            loadDrawn()
            pickedChanged()
            pictureChanged()
            refreshStudioProbe()
            followDraft()
            // Mid-drag only marked: the save is scheduled when it ends (`setDragging`).
            if dragging { unsaved = true } else { scheduleAutosave(); fillStale() }
        }
    }
    /// What Auto set when it last ran on this variant (`Variant.auto`); nil if it never ran or
    /// Reset cleared it.
    @Published var autoBaseline: EditSettings? {
        didSet { if autoBaseline != oldValue { scheduleAutosave() } }
    }

    /// The picture: its own object, watched only by the canvas, so a new render doesn't redraw
    /// the panel.
    let picture = MacEditorPicture()
    let scopes = ScopeTraces()
    /// Where the pixel under the pointer lands on the vectorscope.
    lazy var probe = PixelProbe(picture: picture)
    /// The scopes shown above the panel, each turned on or off there; remembered on this Mac.
    /// None shown: none are measured.
    @Published var shownScopes: Set<ScopeKind> = MacEditorModel.savedScopes {
        didSet {
            guard shownScopes != oldValue else { return }
            UserDefaults.standard.set(shownScopes.map(\.rawValue), forKey: Self.scopesKey)
            guard shownScopes.isEmpty != oldValue.isEmpty else { return }
            if shownScopes.isEmpty { scopes.clear(); lastShownScopes = oldValue }
            requestRender()
            scheduleDetail()
        }
    }
    var showScopes: Bool { !shownScopes.isEmpty }
    /// The vectorscope's magnification (1 or 2, clicked on it): the engine bins its trace at
    /// this zoom, so a change measures again.
    @Published var scopeZoom: Double = 1 {
        didSet {
            guard scopeZoom != oldValue, showScopes else { return }
            requestRender()
            scheduleDetail()
        }
    }
    /// The scopes shown before they were all hidden: what marking an area brings back.
    private var lastShownScopes = Set(ScopeKind.allCases)

    /// The part of the picture the scopes measure (normalized, in the finished picture), drawn
    /// over the picture; nil: they measure what's on screen. Dragged out with the scopes' Area
    /// button (or R) armed; kept while the framing stays, cleared for the next photo. Setting
    /// it (or clearing it) disarms the drag.
    @Published var scopeRegion: CGRect? {
        didSet {
            selectingScopeRegion = false
            guard scopeRegion != oldValue else { return }
            // Shown now, they measure it (`shownScopes` renders).
            if scopeRegion != nil, !showScopes { shownScopes = lastShownScopes; return }
            guard showScopes else { return }
            requestRender()
            scheduleDetail(settle: .zero)
        }
    }
    /// The next drag over the picture sets the scopes' area (a click clears it).
    @Published var selectingScopeRegion = false {
        didSet {
            guard selectingScopeRegion, !oldValue else { return }
            pickingNeutral = false
        }
    }

    /// What the scopes measure now, in the picture shown (normalized).
    var scopeTarget: CGRect {
        if cropping { return PhotoEngine.wholePicture }
        return scopeRegion ?? visible
    }

    enum ScopeKind: String, CaseIterable, Identifiable {
        case histogram = "Histogram", vectorscope = "Vectorscope", waveform = "Waveform"
        var id: String { rawValue }
    }

    private static let scopesKey = "editor.scopes"
    private static var savedScopes: Set<ScopeKind> {
        guard let saved = UserDefaults.standard.stringArray(forKey: scopesKey) else { return Set(ScopeKind.allCases) }
        return Set(saved.compactMap(ScopeKind.init(rawValue:)))
    }

    /// The panel's tab: a tool before the divider (Crop and Remove are `frameTool`s).
    @Published var tool = Tool.opening {
        didSet {
            guard tool != oldValue else { return }
            if tool == .masks || tool == .portrait { findMasks() }
            if tool == .portrait { measureSplitIfMissing() }
            if tool == .stock { scheduleThumbnails(); Task { await refreshRefinedStocks() } }
            if tool != .masks { selectionOpen = false; showMask = false }
            if tool != .detail { showBlurMap = false }
            if tool != .light { toneMap = nil }
            if tool != .portrait { showPortrait = false }
            if tool != .detail, tool != .masks { showSharpening = false }
            if tool != .light { pickingNeutral = false }
            pickedChanged()
            rangesPageChanged()
            beforePageChanged()
        }
    }

    /// The tools that change what's in the frame, run as modes (Crop, Remove), not tabs.
    enum FrameTool {
        case crop, remove
        var tool: Tool { self == .crop ? .crop : .remove }
    }

    /// Crop or Remove while it's on (docs/PORTRAIT-PLAN.md › Crop and Remove as tool modes): its
    /// panel over the tabs, with Cancel and Done; the tab under it as it was left. Nil when none is.
    @Published private(set) var frameTool: FrameTool? {
        didSet {
            guard frameTool != oldValue else { return }
            if oldValue == .remove { selectedRemoval = nil; endRemoving() }
            if frameTool == .remove { beginRemoving() }
            if (oldValue == .crop) != (frameTool == .crop) { cropFrameChanged() }
            beforePageChanged()
        }
    }
    /// The edit when the tool started: what Cancel puts back of the tool's part.
    private var frameToolStart: EditSettings?

    /// The tool the Reset at the top of the panel resets: the frame tool while one's on.
    var panelTool: Tool { frameTool?.tool ?? tool }

    /// Crop or Remove started (its toolbar button, C or R); the same one again is its Done, and
    /// the other one ends it with Done first. Before and Split go off for Crop's frame.
    func startTool(_ t: FrameTool) {
        guard phase == .ready, proposal == nil else { return }
        let again = frameTool == t
        finishTool(keep: true)
        guard !again else { return }
        pickingNeutral = false
        pickingColor = nil
        selectingScopeRegion = false
        if isSelectingObject { cancelSelecting() }
        if t == .crop { comparing = false; showingOriginal = false }
        frameToolStart = settings
        frameTool = t
    }

    /// Done (`keep`) or Cancel: Cancel puts the tool's part of the edit back as it was when it
    /// started, one undo step. Nothing if no tool's on.
    func finishTool(keep: Bool) {
        guard let t = frameTool else { return }
        let start = frameToolStart
        // The tool off first, then the edit put back: one render for both.
        frameToolStart = nil
        frameTool = nil
        if !keep, let start {
            // A fill still under way would land after: dropped.
            if t == .remove, filling != nil { fills.reset() }
            var s = settings
            s.copy(t.tool.part, from: start)
            if s != settings { settings = s }
            if t == .crop { syncAspect() }
        }
    }

    /// A tab (its click or ⌘number): the tool that's on ends with Done, then the tab shows.
    func showTool(_ t: Tool) {
        finishTool(keep: true)
        tool = t
    }
    /// The tools' and Color pages' dots (`EditResetting`).
    @Published var changes = EditChanges()
    /// The Color tool's page (the kit's `ColorPage`). Curves and the warp mesh are the
    /// Refinery's (docs/STOCK-REFINERY-PLAN.md).
    @Published var colorPage = ColorPage.basic {
        didSet {
            if colorPage != .editor { showRange = false }
            if colorPage != .editor { pickingColor = nil }
            refreshStudioProbe()
            beforePageChanged()
        }
    }
    /// The selected mask's colour tools: the page open, nil while they're closed.
    @Published var maskColorPage: MaskColorPage? {
        didSet {
            guard maskColorPage != oldValue else { return }
            rangesPageChanged()
        }
    }
    @Published var refineryPage = RefineryPage.editor {
        didSet {
            if refineryPage != .editor { showRange = false }
            if pickingColor == .range, refineryPage != .editor { pickingColor = nil }
            if pickingColor == .curvePoint, refineryPage != .curves { pickingColor = nil }
            refreshStudioProbe()
        }
    }

    // MARK: Colour editor

    /// The editor page's selected range (`ColorStudio.ranges`).
    @Published var selectedRange: UUID? {
        didSet { if showRange, selectedRange != oldValue { requestRender() } }
    }
    /// Show Range: the picture grey but for the selected range's colours.
    @Published var showRange = false {
        didSet { if showRange != oldValue { requestRender() } }
    }
    /// The colour dropper: the next click on the picture adds a range there.
    @Published var pickingColor: ColorPick? {
        didSet { if pickingColor != nil { pickingNeutral = false; selectingScopeRegion = false } }
    }
    /// The photo's colours as they reach the colour editor.
    lazy var studioProbe = StudioProbe(pointer: probe)
    private var studioProbeTask: Task<Void, Never>?

    /// The colour editor the pages edit: the Refinery's draft stock's while it's open (curves and
    /// warp too), the selected mask's while its Ranges show (`maskStudioLayer`), else the photo's own.
    var studio: ColorStudio {
        get { refinery?.draft.studio ?? settings[keyPath: editStudio] }
        set {
            if refinery != nil { changeDraft { $0.studio = newValue } } else { settings[keyPath: editStudio] = newValue }
        }
    }

    /// Where in the edit the pages' colour editor is: the mask's (`maskStudioLayer`), else the photo's.
    private var editStudio: WritableKeyPath<EditSettings, ColorStudio> {
        maskStudioLayer.map { \EditSettings.[layer: $0].colorStudio } ?? \.colorStudio
    }

    /// Left a page with ranges (another tab, mask page or mask): the dropper and Show Range off.
    private func rangesPageChanged() {
        if !onRangesPage { pickingColor = nil; showRange = false }
        refreshStudioProbe()
    }

    /// The layer whose ranges the Masks tool shows: the selected mask's with colour tools (People:
    /// its skin), while its Ranges page is open.
    var maskStudioLayer: UUID? {
        guard refinery == nil, tool == .masks, maskColorPage == .ranges else { return nil }
        return selectedItem?.layers.first { $0.region.hasColorTools }?.id
    }

    /// The pages that read the photo's colours are showing.
    var readsPhotoColours: Bool {
        if refinery != nil { return refineryPage != .balance }
        return onRangesPage
    }

    /// The editor page with a range to show: the Color tool's, a mask's, or the Refinery's.
    private var onRangesPage: Bool {
        refinery != nil ? refineryPage == .editor : (tool == .color && colorPage == .editor) || maskStudioLayer != nil
    }

    private var showsRange: Bool {
        showRange && onRangesPage && !showingOriginal && studio.ranges.contains { $0.id == selectedRange }
    }

    /// The picture as the colour editor gets it: the photo's edit without its colour editor (and a
    /// mask's without the mask's, which comes before the photo's); in the Refinery, the base stock
    /// and the draft's wheels without the draft's colour editor or the photo's colour tools (the
    /// photo's go on top of the stock's).
    private var beforeStudio: EditSettings {
        var s = settings
        if let r = refinery, refining != nil {
            let d = r.draft
            // On a tone curve, the picture before the tone curves: what the curve reads. On the Tone
            // page, before the film tone too (and the curves and wheels after it): what its sketch
            // reads across.
            let onTone = refineryPage == .tone
            let tones = onTone || (refineryPage == .curves && curveChoice.isTone) ? ToneCurves() : d.tones
            let bare = StockVersion(stock: d.stock, base: d.base, baseAmount: d.baseAmount, studio: ColorStudio(),
                                    grading: onTone ? ColorGrading() : d.grading,
                                    tones: tones, film: onTone ? FilmTone() : d.film)
            RefinedStocks.shared.register(bare)
            s.stock = RefinedStocks.stockID(forVersion: bare.id)
            s.colorGrading = ColorGrading()
        }
        s.colorStudio = ColorStudio()
        if let id = maskStudioLayer { s[layer: id].colorStudio = ColorStudio() }
        return s
    }

    /// Renders the picture as the colour editor gets it (`StudioProbe`), when what's before it changed.
    private func refreshStudioProbe() {
        guard readsPhotoColours, phase == .ready, !dragging, let engine else { return }
        let s = beforeStudio.colourEditorInput
        guard studioProbe.settings != s else { return }
        studioProbeTask?.cancel()
        let masks = masks.masks, generation = self.generation
        studioProbeTask = Task {
            let image = await Background.editor {
                engine.render(PhotoEngine.RenderRequest(settings: s, masks: masks, scopes: false, interactive: false))?.image
            }
            guard !Task.isCancelled, generation == self.generation, let image else { return }
            studioProbe.set(image, settings: s)
        }
    }

    /// A click on the picture with the colour dropper armed; `point` normalized in the picture shown.
    func pickColor(at point: CGPoint) {
        guard let pick = pickingColor else { return }
        guard let linear = studioProbe.color(at: point) else {
            say("The photo's colours aren't read yet. Try again in a moment.")
            return
        }
        switch pick {
        case .range:
            pickingColor = nil
            // A range that already takes the colour is selected, not stacked on (as on the phone).
            if let taking = studio.range(taking: linear) {
                selectedRange = taking.id
                return
            }
            guard let range = ColorRange.picked(linear: linear) else {
                say("That's nearly grey: pick something with some colour.")
                return
            }
            addRange(range)
        case .curvePoint:
            // Stays armed for more points (its chip or Esc puts it away).
            addCurvePoint(x: curveChoice.x(linear: linear))
        }
    }

    func addRange(_ range: ColorRange) {
        guard studio.append(range) else {
            say("The editor holds \(ColorStudio.maxRanges) ranges. Delete one first.")
            return
        }
        selectedRange = range.id
    }

    func deleteRange(_ id: UUID) {
        let next = studio.removeRange(id)
        if selectedRange == id { selectedRange = next }
    }

    /// The Refinery's curve shown (`StudioCurvesPage`).
    @Published var curveChoice = CurveChoice.tone(.luma) {
        didSet { if curveChoice.isTone != oldValue.isTone { refreshStudioProbe() } }
    }

    /// A curve in the Refinery: the stock's tone curves or the colour editor's.
    func curve(_ choice: CurveChoice) -> ColorCurve {
        switch choice {
        case .tone(let kind): return draft.tones[kind]
        case .colour(let kind): return studio[kind]
        }
    }

    func setCurve(_ choice: CurveChoice, _ curve: ColorCurve) {
        switch choice {
        case .tone(let kind): changeDraft { $0.tones[kind] = curve }
        case .colour(let kind):
            var studio = self.studio
            studio[kind] = curve
            self.studio = studio
        }
    }

    /// A point on `choice`'s curve (the one shown) at `x`, on the curve as it is (a flat curve
    /// gets its anchors first, so the point bends only its neighbourhood). Returns the point's
    /// index: the new one, or the one already at `x`.
    @discardableResult
    func addCurvePoint(x: Double, on choice: CurveChoice? = nil) -> Int {
        let choice = choice ?? curveChoice
        var curve = self.curve(choice)
        let periodic = choice.periodic
        let x = periodic ? x - floor(x) : min(max(x, 0), 1)
        if curve.points.isEmpty {
            curve.points = choice.anchors.filter { abs(periodic ? ColorStudio.hueOffset($0, x) : $0 - x) > 0.05 }
                .map { .init(x: $0, y: 0) }
        }
        let i = curve.points.firstIndex { abs($0.x - x) < 0.005 } ?? {
            let i = curve.points.firstIndex { $0.x > x } ?? curve.points.count
            curve.points.insert(.init(x: x, y: curve.value(at: x, periodic: periodic)), at: i)
            return i
        }()
        if curve != self.curve(choice) { setCurve(choice, curve) }
        return i
    }

    func duplicateRange(_ id: UUID) {
        guard let range = studio[range: id] else { return }
        addRange(range.duplicated)
    }


    // MARK: Refinery

    /// The Refinery (docs/STOCK-REFINERY-PLAN.md, milestone 4): a refined stock being made or
    /// changed, shown on the photo open. Its draft is a `StockVersion` registered on this Mac
    /// only (`RefinedStocks`), never written until saved: the photo's edit points at it while
    /// the Refinery is open, so the picture, zoom and scopes show it as any stock. Autosave waits
    /// (`refining`); Cancel, or leaving the photo, puts the photo's edit back; Save writes the
    /// stock and keeps the photo on it as one undo step. Paging on, the draft goes on the next photo.
    struct Refinery: Equatable {
        /// The refined stock's id: made when the Refinery opened for a new one.
        let stock: UUID
        /// Changing a saved stock (Save makes a new version); else making one.
        let existing: Bool
        var name: String
        var draft: StockVersion
        /// The draft as it opened, for whether there's anything to save.
        let opened: StockVersion
        /// Save Colour as Stock: the photo whose own colour moved into the draft (cleared from its
        /// edit while the draft is on it, so it isn't there twice). A duplicate of it (⌘D) takes
        /// its place.
        var colourFrom: VariantRef?
    }

    @Published private(set) var refinery: Refinery? {
        didSet { beforePageChanged() }
    }
    /// The open photo's edit before the draft went on it: what Cancel or leaving puts back. Set
    /// while the draft is on the photo; autosave waits meanwhile.
    private var refining: EditHistory?
    /// The saved refined stocks, for the stock grid (`LightsmithLibrary.refinedStocks`).
    @Published private(set) var refinedStocks: [RefinedStock] = []
    /// The last update of photos to a stock's new version, until undone or another is made.
    @Published private(set) var lastStockUpdate: (edit: BatchEdit, name: String)?
    /// The Refinery's Save is writing: its controls wait.
    @Published private(set) var savingRefinery = false

    /// A new refined stock, starting from the photo's stock: a built-in stock at its Intensity
    /// (a custom LUT: Standard), or a copy of a refined stock's settings.
    func newStock() {
        let id = UUID()
        if let version = EditRenderer.refinedStock(settings) {
            let name = RefinedStocks.shared.name(ofVersion: version.id) ?? "Refined"
            openRefinery(Refinery(stock: id, existing: false, name: "\(name) Copy",
                                  draft: copy(version, stock: id), opened: copy(version, stock: id), colourFrom: nil))
        } else {
            let base = settings.look == nil ? StockLibrary.stock(settings.stock) ?? StockLibrary.standard : StockLibrary.standard
            guard let base else { return }
            let amount = settings.look == nil ? settings.stockAmount : 1
            let draft = StockVersion(stock: id, base: base.id, baseAmount: amount, studio: ColorStudio())
            openRefinery(Refinery(stock: id, existing: false, name: "\(base.name) Refined", draft: draft, opened: draft,
                                  colourFrom: nil))
        }
    }

    /// Save Colour as Stock: the photo's ranges, Density, Offset and wheels made into a new
    /// refined stock on its built-in stock. Only on a built-in stock.
    var canSaveColourAsStock: Bool {
        settings.look == nil && settings.refinedVersion == nil && StockLibrary.stock(settings.stock) != nil
            && !(settings.colorStudio.isNeutral && settings.colorGrading.isNeutral)
    }

    func saveColourAsStock() {
        guard canSaveColourAsStock, let base = StockLibrary.stock(settings.stock) else { return }
        let id = UUID()
        let draft = StockVersion(stock: id, base: base.id, baseAmount: settings.stockAmount, studio: settings.colorStudio,
                                 grading: settings.colorGrading)
        openRefinery(Refinery(stock: id, existing: false, name: "\(base.name) Refined", draft: draft,
                              opened: StockVersion(stock: id, base: base.id, baseAmount: settings.stockAmount, studio: ColorStudio()),
                              colourFrom: photo))
    }

    /// Edit in Refinery: a saved stock's latest version.
    func editInRefinery(_ stock: UUID) {
        guard let saved = refinedStocks.first(where: { $0.id == stock }) ?? (settings.refinedVersion
                .flatMap { RefinedStocks.shared.version($0) }.flatMap { v in refinedStocks.first { $0.id == v.stock } }),
              let version = RefinedStocks.shared.version(saved.version), version.isReadable
        else {
            say("That stock can't be changed here.")
            return
        }
        guard !saved.isReadOnly else {
            say("\(saved.displayName) was made by a newer Lightsmith: update this Mac to change it.")
            return
        }
        openRefinery(Refinery(stock: saved.id, existing: true, name: saved.name, draft: version, opened: version, colourFrom: nil))
    }

    /// The refined stock the photo is on, if it's a saved one this Mac can change.
    var editableStock: RefinedStock? {
        guard let version = EditRenderer.refinedStock(settings) else { return nil }
        return refinedStocks.first { $0.id == version.stock && !$0.isReadOnly }
    }

    private func copy(_ v: StockVersion, stock: UUID) -> StockVersion {
        StockVersion(stock: stock, base: v.base, baseAmount: v.baseAmount, studio: v.studio, grading: v.grading, tones: v.tones,
                     film: v.film, effects: v.effects)
    }

    private func openRefinery(_ r: Refinery) {
        guard phase == .ready, !readOnly, refinery == nil else { return }
        RefinedStocks.shared.register(r.draft)
        selectedRange = nil
        showRange = false
        pickingColor = nil
        refineryPage = .editor
        refinery = r
        applyDraft()
        refreshStudioProbe()
    }

    /// The draft onto the photo open: its edit kept first (what Cancel puts back), the change
    /// still waiting written, then the stock pointed at the draft at full Intensity.
    private func applyDraft() {
        guard let r = refinery, phase == .ready, !readOnly else { return }
        if refining == nil {
            if unsaved, let photo, let library = session.library {
                // Written now, as the draft's never is; if it fails, it's written again once the
                // draft comes off (`takeDraftOff`).
                let edit = currentEdit
                unsaved = false
                autosaveTask?.cancel()
                writeBeforeDraftFailed = false
                Task { if await !write(edit, to: photo, in: library) { writeBeforeDraftFailed = true } }
            }
            refining = checkpoint()
            var s = settings
            if r.colourFrom == photo {
                s.colorStudio = ColorStudio()
                s.colorGrading = ColorGrading()
            }
            // Picked as from the grid (its grain and halation as the stock starts them; Save
            // keeps them, Cancel puts the photo's own back), at full Intensity.
            s = StockChoice.refined(r.draft.id).applied(to: s)
            s.stockAmount = 1
            settings = s
            beginUndoScope()
        } else {
            settings.stock = RefinedStocks.stockID(forVersion: r.draft.id)
        }
    }

    /// Changes the draft: a new version (never written), the photo pointed at it.
    func changeDraft(_ change: (inout DraftSettings) -> Void) {
        guard let r = refinery else { return }
        let d = r.draft
        var parts = DraftSettings(base: d.base, baseAmount: d.baseAmount, studio: d.studio, grading: d.grading, tones: d.tones,
                                  film: d.film, effects: d.effects)
        change(&parts)
        let next = StockVersion(stock: r.stock, base: parts.base, baseAmount: parts.baseAmount, studio: parts.studio,
                                grading: parts.grading, tones: parts.tones, film: parts.film, effects: parts.effects)
        guard next != d else { return }
        RefinedStocks.shared.register(next)
        refinery?.draft = next
        // The photo on the new version; its grain and halation start again only when the
        // stock's starting effects changed (the Stock page), never for a colour or tone change.
        if refining != nil {
            if next.startingEffects != d.startingEffects {
                settings = StockChoice.refined(next.id).applied(to: settings)
            } else {
                settings.stock = RefinedStocks.stockID(forVersion: next.id)
            }
        }
    }

    /// What the Refinery's controls change.
    struct DraftSettings {
        var base: String
        var baseAmount: Double
        var studio: ColorStudio
        var grading: ColorGrading
        var tones: ToneCurves
        var film: FilmTone
        /// The grain and halation a photo starts with on the stock; nil: the base stock's.
        var effects: FilmEffects?
    }

    /// The draft's settings, for the Refinery's controls.
    var draft: DraftSettings {
        get {
            let d = refinery?.draft
            return DraftSettings(base: d?.base ?? StockLibrary.standardID, baseAmount: d?.baseAmount ?? 1,
                                 studio: d?.studio ?? ColorStudio(), grading: d?.grading ?? ColorGrading(),
                                 tones: d?.tones ?? ToneCurves(), film: d?.film ?? FilmTone(), effects: d?.effects)
        }
        set { changeDraft { $0 = newValue } }
    }

    /// Undo and redo step through the draft's versions: the Refinery follows the photo's stock.
    private func followDraft() {
        guard let r = refinery, refining != nil, let v = EditRenderer.refinedStock(settings), v.stock == r.stock,
              v != r.draft else { return }
        refinery?.draft = v
    }

    var refineryChanged: Bool {
        guard let r = refinery else { return false }
        return r.draft != r.opened || r.colourFrom != nil
    }

    func renameDraft(_ name: String) { refinery?.name = name }

    /// A new stock can always be saved; a changed one once its settings or name differ.
    var canSaveRefinery: Bool {
        guard let r = refinery else { return false }
        guard !savingRefinery else { return false }
        return !r.existing || refineryChanged || refinedStocks.first { $0.id == r.stock }?.name != r.name
    }

    /// Cancel: the photo's edit as it was, the draft gone.
    func cancelRefinery() {
        takeDraftOff()
        refinery = nil
        selectedRange = nil
        showRange = false
        pickingColor = nil
        refreshStudioProbe()
    }

    /// The photo's edit as before the draft went on it, its undo steps since gone; nothing to save.
    private func takeDraftOff() {
        guard let checkpoint = refining else { return }
        refining = nil
        rollBack(to: checkpoint)
        autosaveTask?.cancel()
        unsaved = false
        if writeBeforeDraftFailed {
            writeBeforeDraftFailed = false
            scheduleAutosave()
        }
    }

    /// The edit's change waiting when the draft went on couldn't be written: it's tried again
    /// when the draft comes off.
    private var writeBeforeDraftFailed = false

    /// Save: the stock written (a new one, or a new version of the one changed), the photo kept on
    /// it as one undo step; then, for a stock changed, whether to update the photos and presets on
    /// its older versions.
    func saveRefinery() {
        guard let r = refinery, let library = session.library else { return }
        let name = r.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            say("Name the stock first.")
            return
        }
        let d = r.draft
        savingRefinery = true
        Task {
            defer { savingRefinery = false }
            do {
                if r.existing {
                    if await library.refinedStock(r.stock)?.name != name { try await library.renameRefinedStock(r.stock, to: name) }
                    try await library.saveRefinedStock(r.stock, base: d.base, baseAmount: d.baseAmount, studio: d.studio,
                                                       grading: d.grading, tones: d.tones, film: d.film, effects: d.effects)
                } else {
                    try await library.createRefinedStock(id: r.stock, name: name, base: d.base, baseAmount: d.baseAmount,
                                                         studio: d.studio, grading: d.grading, tones: d.tones, film: d.film,
                                                         effects: d.effects)
                }
            } catch {
                say("Couldn't save the stock: \(error.localizedDescription)", error: true)
                return
            }
            guard refinery?.stock == r.stock else { return }
            // The photo on the saved version, as one step from its edit before the Refinery (at
            // its own Intensity if it was on this stock already).
            if let checkpoint = refining {
                // On the version written, whatever the draft became meanwhile.
                var final = settings
                final.stock = RefinedStocks.stockID(forVersion: d.id)
                let before = checkpoint.committed.settings
                if let was = EditRenderer.refinedStock(before), was.stock == r.stock { final.stockAmount = before.stockAmount }
                refining = nil
                rollBack(to: checkpoint)
                settings = final
            }
            refinery = nil
            selectedRange = nil
            showRange = false
            pickingColor = nil
            refreshStudioProbe()
            await refreshRefinedStocks()
            say(r.existing ? "Saved \(name)." : "Saved \(name): it's in the stock grid.")
            guard r.existing else { return }
            await saveNow()
            await askToUpdate(r.stock, name: name, in: library)
        }
    }

    /// The update prompt (docs/STOCK-REFINERY-PLAN.md, "Stock versions"): the photos and presets
    /// on an older version of the stock moved to its latest in one step, or left.
    private func askToUpdate(_ stock: UUID, name: String, in library: LightsmithLibrary) async {
        let (variants, presets) = await library.onOlderVersions(of: stock)
        guard !variants.isEmpty || !presets.isEmpty else { return }
        var counts: [String] = []
        if !variants.isEmpty { counts.append(variants.count == 1 ? "1 photo" : "\(variants.count) photos") }
        if !presets.isEmpty { counts.append(presets.count == 1 ? "1 preset" : "\(presets.count) presets") }
        let alert = NSAlert()
        alert.messageText = "Update \(counts.joined(separator: " and ")) to the new \(name)?"
        alert.informativeText = "They use an earlier version of \(name). Update moves them all to this one (their other settings stay); Leave keeps them as they are."
        alert.addButton(withTitle: "Update")
        alert.addButton(withTitle: "Leave Them")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let edit = await library.updateToLatestVersion(of: stock)
        lastStockUpdate = (edit, name)
        session.changed()
        var done = "Updated \(counts.joined(separator: " and ")) to the new \(name)."
        if !edit.skipped.isEmpty { done += " \(edit.skipped.count) couldn't be: \(edit.skipped.map(\.0).joined(separator: ", "))." }
        say(done)
    }

    /// Takes back the last update to a stock's new version. The photo open, if it was one, takes
    /// its earlier recipe as an undo step (as a paste's undo does, `PasteModel`).
    func undoStockUpdate() {
        guard let (edit, name) = lastStockUpdate, let library = session.library else { return }
        lastStockUpdate = nil
        Task {
            if let photo, edit.writes.contains(where: { $0.ref == photo }) { await saveNow() }
            let left = Set(await library.undo(edit))
            if let photo, !left.contains(photo), let before = edit.writes.first(where: { $0.ref == photo })?.before {
                takeFromLibrary(settings: before.settings, auto: before.auto)
            }
            session.changed()
            say("Put the photos back on their earlier \(name).")
        }
    }

    func refreshRefinedStocks() async {
        guard let library = session.library else { return }
        let stocks = await library.refinedStocks()
        guard stocks != refinedStocks else { return }
        refinedStocks = stocks
        thumbnailsFor = nil
        scheduleThumbnails()
    }

    func renameStock(_ stock: RefinedStock, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != stock.name, let library = session.library else { return }
        Task {
            do { try await library.renameRefinedStock(stock.id, to: name) } catch {
                say("Couldn't rename: \(error.localizedDescription)", error: true)
            }
            await refreshRefinedStocks()
        }
    }

    /// Deletes the stock's name: the photos and presets on it keep rendering as they are.
    func deleteStock(_ stock: RefinedStock) {
        let alert = NSAlert()
        alert.messageText = "Delete \(stock.displayName)?"
        alert.informativeText = "It leaves the stock grid on every device. Photos and presets on it keep their look."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn, let library = session.library else { return }
        Task {
            do { try await library.deleteRefinedStock(stock.id) } catch {
                say("Couldn't delete: \(error.localizedDescription)", error: true)
            }
            await refreshRefinedStocks()
        }
    }

    /// The Refinery page's Reset: its values back to none.
    func resetRefineryPage() {
        changeDraft { d in
            switch refineryPage {
            case .stock: d.effects = nil
            case .editor: d.studio.ranges = []
            case .balance:
                d.grading = ColorGrading()
                d.studio.master = ColorGrading.Wheel()
                d.studio.density = 0
            case .tone: d.film = FilmTone()
            case .curves:
                for kind in ColorCurve.Kind.allCases { d.studio[kind] = ColorCurve() }
                d.tones = ToneCurves()
            case .warp: d.studio.warp = ColorWarp()
            }
        }
    }

    func isAdjusted(_ page: RefineryPage) -> Bool {
        guard let d = refinery?.draft else { return false }
        switch page {
        case .editor: return !d.studio.ranges.isEmpty
        case .balance: return !d.grading.isIdentity || !d.studio.master.isIdentity || abs(d.studio.density) > 0.001
        case .stock: return d.effects != nil
        case .tone: return !d.film.isIdentity
        case .curves: return d.studio.usesCurves || !d.tones.isIdentity
        case .warp: return !d.studio.warp.isIdentity
        }
    }

    /// The crop frame shows: Crop is on, and neither Before nor Split is (each hides it until
    /// it's off). The whole picture under the frame.
    var cropping: Bool { frameTool == .crop && !comparing && !showingOriginal }

    /// The crop frame shown or hidden: the picture uncropped or cropped.
    private func cropFrameChanged() {
        picture.clearDetail()
        requestRender()
        scheduleDetail()
    }

    /// The slider (or wheel) being dragged: renders approximate until it's let go.
    @Published private(set) var activeControl: UUID?
    /// Straighten, Vertical or Horizontal is being dragged: the picture shows a fine grid.
    @Published var straightening = false
    var dragging: Bool { activeControl != nil }


    /// Claude's proposal (docs/CLAUDE-MCP-PLAN.md › Propose): sliders set to values Claude chose,
    /// shown on the picture while it's open, over the panel's tabs, until the owner applies all of
    /// it (one undo step) or dismisses it. Another photo, or another proposal, dismisses it. The
    /// tools and Auto wait meanwhile (`startTool`, `auto`).
    @Published private(set) var proposal: ClaudeProposal? {
        // Current's own didSet redraws when it was on.
        didSet { if showingCurrent { showingCurrent = false } else { pictureChanged() } }
    }
    /// The picture shows the edit as it is, not the proposal (the proposal panel's Current).
    @Published var showingCurrent = false {
        didSet { if showingCurrent != oldValue { pictureChanged() } }
    }
    /// The proposal's cards the owner unchecked: left out of the picture and of Apply.
    @Published private(set) var proposalExcluded: Set<ProposalCard> = [] {
        didSet { if proposalExcluded != oldValue, showsProposal { pictureChanged() } }
    }
    /// How the last proposal ended, for Claude's get_photo (an open one is `proposal`): kept past
    /// it, so a photo reopened still says it was closed.
    private var proposalEnded: (key: String, outcome: ClaudeProposal.Outcome)?
    /// What became of the last proposal on the photo `key`.
    func proposalOutcome(on key: String) -> ClaudeProposal.Outcome? {
        if let proposal { return proposal.photoKey == key ? .open : nil }
        return proposalEnded.flatMap { $0.key == key ? $0.outcome : nil }
    }
    /// A tool or Claude's proposal is over the panel's tabs.
    var coversTabs: Bool { frameTool != nil || proposal != nil }
    /// The picture shows the proposal now.
    var showsProposal: Bool { proposal != nil && !showingCurrent && !showingOriginal }

    /// Opens Claude's proposal for the photo `key`, in place of any open one. Throws, for Claude,
    /// when it can't be shown: another photo is open, or the owner is in a tool.
    func propose(key: String, reason: String, plan: ClaudePlan) throws {
        guard phase == .ready, photo?.key == key else {
            throw MCPToolError("The editor went to another photo. Ask the owner which photo to work on.")
        }
        guard frameTool == nil, refinery == nil, !isSelectingObject else {
            throw MCPToolError("The owner is in the middle of a tool (Crop, Remove, a selection or the Refinery). Ask them to finish it, then propose again.")
        }
        proposalExcluded = []
        proposal = ClaudeProposal(photoKey: key, reason: reason, plan: plan)
    }

    /// Puts a card of the open proposal back, or leaves it out; the picture follows at once.
    func setProposalCard(_ card: ProposalCard, included: Bool) {
        guard proposal != nil else { return }
        if included { proposalExcluded.remove(card) } else { proposalExcluded.insert(card) }
    }

    /// The proposal's checked cards applied, as one step marked as Claude's. Nothing checked:
    /// nothing to apply.
    func applyProposal() {
        guard let open = proposal else { return }
        let excluded = proposalExcluded
        let cards = open.plan.cards
        guard cards.contains(where: { !excluded.contains($0) }) else { return }
        let new = open.plan.apply(to: settings, excluding: excluded).settings
        let leftOut = cards.filter(excluded.contains).map { $0.title(in: settings) }
        dismissProposal(leftOut.isEmpty ? .applied : .partlyApplied(leftOut: leftOut))
        step(to: EditSnapshot(settings: new, auto: autoBaseline), kind: .claude, saves: true)
    }

    func dismissProposal(_ outcome: ClaudeProposal.Outcome = .dismissed) {
        guard let open = proposal else { return }
        proposalEnded = (open.photoKey, outcome)
        proposal = nil
    }

    /// Before (`\`, or hold Space), in place of the edit: what `beforeSettings` shows. Turns off
    /// the split.
    @Published var showingOriginal = false {
        didSet {
            guard showingOriginal != oldValue else { return }
            if showingOriginal { comparing = false }
            pictureChanged()
        }
    }
    /// Before is the whole photo before this edit (⇧ with `\`, Space, Y or the toolbar's
    /// buttons), not the page's. Kept until Before or Split is asked for again.
    @Published var beforeWhole = false {
        didSet { beforePageChanged() }
    }

    /// What Before and the split's left side show: the edit as the page's Reset would leave it
    /// (`pageBefore`), or the photo before this edit (no edits but the crop and rotation,
    /// `EditSettings.before`) when that's asked for (⇧), in the Refinery, or when the page's
    /// Reset would change nothing. Found once per change (`updateBefore`), while either is on.
    private(set) var beforeSettings = EditSettings()
    /// Before is the page's, not the whole photo's.
    @Published private(set) var beforeIsPage = false
    /// Before's label over the picture: the page it's for, or "Before" for the whole photo.
    var beforeLabel: String { beforeIsPage ? "Before · \(resetName)" : "Before" }

    /// `beforeSettings` found again while Before or the split is on; whether it changed.
    @discardableResult private func updateBefore() -> Bool {
        guard showingOriginal || comparing else { return false }
        // Claude's proposal covers the tabs, and the Refinery has its own pages: the whole photo.
        var page = beforeWhole || refinery != nil || proposal != nil ? nil : pageBefore
        // The split's sides line up: its Before keeps the edit's crop and rotation (Crop's page
        // then has nothing else to show, and it's the whole photo's, which keeps them too).
        if comparing, var p = page {
            p.copy(.geometry, from: settings)
            page = p == settings ? nil : p
        }
        if beforeIsPage != (page != nil) { beforeIsPage = page != nil }
        let s = page ?? settings.before
        guard s != beforeSettings else { return false }
        beforeSettings = s
        return true
    }

    /// Something Before depends on besides the edit changed (the tab, Color page, mask, person,
    /// Crop or Remove, the Refinery, ⇧): Before and the split's left side follow if it changed,
    /// or (`force`) whatever it is.
    private func beforePageChanged(force: Bool = false) {
        guard updateBefore() || force else { return }
        if showingOriginal {
            pictureChanged()
        } else {
            dropStaleBeforeDetail()
            scheduleBefore()
            scheduleBeforeDetail(settle: .zero)
        }
    }

    /// `\` and Y (`whole`: with ⇧): Before or the split on, for the page or the whole photo;
    /// the same again turns it off, the other kind switches to it.
    func toggle(_ shown: ReferenceWritableKeyPath<MacEditorModel, Bool>, whole: Bool) {
        guard phase == .ready else { return }
        let switching = self[keyPath: shown] && beforeWhole != whole
        beforeWhole = whole
        if !switching { self[keyPath: shown].toggle() }
    }

    /// While Space is held: Before (`whole`: with ⇧), or with Claude's proposal open the edit
    /// without it; what was shown comes back on `releaseBefore`.
    private var held: (shown: ReferenceWritableKeyPath<MacEditorModel, Bool>, was: Bool, wasWhole: Bool)?
    func holdBefore(whole: Bool) {
        // Space down again with one still held: its key-up was lost (⌘Tab away), so that one ends.
        releaseBefore()
        guard phase == .ready else { return }
        let shown = proposal != nil ? \MacEditorModel.showingCurrent : \MacEditorModel.showingOriginal
        held = (shown, self[keyPath: shown], beforeWhole)
        if proposal == nil { beforeWhole = whole }
        self[keyPath: shown] = true
    }
    func releaseBefore() {
        guard let (shown, was, wasWhole) = held else { return }
        held = nil
        self[keyPath: shown] = was
        beforeWhole = wasWhole
    }
    /// RAFs whose LibRaw DNG is being made (`prepareBacking`).
    private var backingsPreparing: Set<URL> = []
    /// The picture as what all sharpening adds (`SharpeningMap`): the eye beside RAW Sharpening,
    /// Sharpening and a mask's Sharpening. Off when leaving Detail and Masks.
    @Published var showSharpening = false {
        didSet {
            guard showSharpening != oldValue else { return }
            pictureChanged()
        }
    }
    /// The picture shown is the sharpening map: the edit's, not Before's or while cropping; only
    /// where our detail develops the decode (a RAF on LibRaw, one of our DNGs), where it's
    /// developed from the held light rather than decoded twice.
    private var showsSharpeningMap: Bool {
        showSharpening && !showingOriginal && frameTool == nil && source?.developsDetail == true
    }

    /// Puts a new engine (a new decode and reading) under the photo open once its LibRaw DNG is
    /// made (until then it showed Core Image's decode of the RAF), or once its backing fails (Core
    /// Image's decode, with its own noise reduction and sharpening, from then on). The
    /// edit, history, zoom and the pictures on screen stay until the new ones replace them, so
    /// nothing flashes.
    private func replaceEngine(_ raw: URL) {
        guard let photo, phase == .ready, let library = session.library else { return }
        let generation = self.generation, engines = self.engines, edge = previewLongEdge
        let baseExposure = settings.baseExposure, versions = settings.maskVersions, readOnly = self.readOnly
        engines.remove(raw)
        Task {
            let made = await Background.editorRAW { () -> Result<PhotoEngine, Error> in
                Result { try engines.engine(for: raw, baseExposure: { _ in baseExposure }, previewLongEdge: edge) }
            }
            guard generation == self.generation, case .success(let engine) = made else { return }
            await library.useSavedMasks(of: photo.key, in: engine.reading, versions: versions, saving: !readOnly)
            guard generation == self.generation else { return }
            engine.heldDecodes = self.engine?.heldDecodes ?? 1
            self.engine = engine
            requestRender()
            scheduleDetail(settle: .zero)
            scheduleThumbnails()
        }
    }

    /// Converts `raw` to its LibRaw DNG in the background, then puts it under the photo if it's
    /// still shown. Skipped if, when its turn comes, the photo isn't shown any more (paging
    /// through a day): opened again, it's asked for again.
    private func prepareBacking(_ raw: URL) {
        guard LibRawBacking.needsPreparing(raw), !backingsPreparing.contains(raw) else { return }
        backingsPreparing.insert(raw)
        say("Reading RAW…")
        let shown = shownRAW
        Task {
            // One at a time with the library's other full-size RAW decodes (hundreds of MB each).
            let result = await Background.raw { () -> Result<String, Error>? in
                guard shown.get() == raw else { return nil }
                return Result { try LibRawBacking.prepare(raw).report }
            }
            backingsPreparing.remove(raw)
            switch result {
            case nil: break
            case .success(let report):
                Self.log.notice("\(report, privacy: .public)")
                if source?.url == raw { replaceEngine(raw) }
            case .failure(let error):
                // It decodes with Core Image now (`LibRawBacking.failed`): a new engine for that.
                say("Couldn't read this RAW in full detail, so it uses Apple's decode: \(error.localizedDescription)", error: true)
                if source?.url == raw { replaceEngine(raw) }
            }
        }
    }

    /// Before and after side by side (Y): Before left of a divider dragged across the picture,
    /// the edit right of it. Stays on from photo to photo; never with `showingOriginal` (each
    /// turns the other off). Crop's frame hides under it (starting Crop turns it off). The engine
    /// holds Before's decode beside the
    /// edit's meanwhile (`PhotoEngine.heldDecodes`), so neither decodes over the other.
    @Published var comparing = false {
        didSet {
            guard comparing != oldValue else { return }
            engine?.heldDecodes = comparing ? 2 : 1
            // Crop's frame hides under the split, and comes back after.
            if frameTool == .crop { cropFrameChanged() }
            if comparing {
                showingOriginal = false
                updateBefore()
                scheduleBefore()
                scheduleBeforeDetail()
            } else {
                dropBefore()
            }
        }
    }
    /// The white-balance dropper is armed: the next click on the picture sets white balance.
    @Published var pickingNeutral = false {
        didSet { if pickingNeutral { selectingScopeRegion = false } }
    }

    @Published private(set) var masks = MasksState.unknown {
        didSet {
            // A preview made with other masks (or none) isn't this edit's picture any more.
            lastExact = nil
            if masks.masks != nil { measureSplitIfMissing() }
            // The split's Before renders with the masks: made again with these. Portrait's person,
            // Before's page, comes with the faces.
            if comparing {
                beforeFor = nil
                dropBeforeDetail()
            }
            beforePageChanged(force: comparing)
        }
    }
    /// The Masks tool's selected item (a layer's id; docs/MASKS-PLAN.md M3); nil: the first.
    @Published var selectedMask: UUID? {
        didSet {
            if selectedMask != oldValue, overlay != nil { overlayChanged() }
            if selectedMask != oldValue {
                pickedChanged()
                // The ranges are the mask's: another mask's aren't selected or shown.
                (selectedRange, showRange, pickingColor) = (nil, false, nil)
                refreshStudioProbe()
                beforePageChanged()
            }
        }
    }
    /// The item the Masks tool is adjusting: the selected one, else the first. Not Portrait's
    /// person and skin (`listedMaskItems`).
    var selectedItem: MaskItem? { settings.listedMaskItem(selected: selectedMask) }

    /// Whether the photo has people or faces (`PhotoReading.hasPeople`), before the Masks or
    /// Portrait tab finds its masks.
    @Published private(set) var photoHasPeople = false
    /// Set when the photo whose people check is waiting is left: the check is skipped.
    private var peopleCheckLeft = OSAllocatedUnfairLock(initialState: false)
    /// The Portrait tab shows (docs/PORTRAIT-PLAN.md): the photo has people or faces, or the edit
    /// uses Portrait.
    var showsPortrait: Bool { settings.showsPortrait(photoHasPeople: photoHasPeople, found: masks.masks) }
    /// Portrait's Person and Skin can be adjusted; its Face, Eyes, Mouth and Hair.
    var portraitHasPeople: Bool { settings.portraitHasPeople(found: masks.masks) }
    var portraitHasFaces: Bool { settings.portraitHasFaces(found: masks.masks) }
    /// The selection of the selected mask whose Edge sliders show (docs/MASKS-PLAN.md M5); nil
    /// or one it doesn't have: its first.
    @Published var selectedSelection: UUID? {
        didSet { if selectedSelection != oldValue { pickedChanged() } }
    }
    /// The selected mask shown over the picture (the Selection strip's eye).
    @Published var showMask = false {
        didSet { if showMask != oldValue { overlayChanged() } }
    }
    /// The Portrait tab's eye: what it found shown over the picture (`MaskOverlay.portrait`).
    @Published var showPortrait = false {
        didSet { if showPortrait != oldValue { overlayChanged() } }
    }

    // MARK: Portrait's people (docs/PER-PERSON-PLAN.md)

    /// Portrait's selected person: a face's index in the masks' faces (largest first); nil: All.
    /// Kept while switching tools; All again on another photo.
    @Published var portraitPerson: Int? {
        didSet {
            if portraitPerson != oldValue, overlay != nil { overlayChanged() }
            beforePageChanged()
        }
    }
    // `PortraitPeopleEditing`: the strip's faces, the selection, the zoom and Reset.
    var portraitMasks: EditMasks? { masks.masks }
    var portraitSourceSize: CGSize? { source?.size }
    var portraitShown: Bool { tool == .portrait && frameTool == nil }

    @Published private var splitMeasuring = SplitMeasuring()
    var portraitSplitFailed: Bool { splitMeasuring.failed }

    /// Masks saved before people were split (`MeasurementKey` 3) split now (`SplitMeasuring`).
    private func measureSplitIfMissing() {
        guard let reading = engine?.reading,
              let started = splitMeasuring.start(masks.masks, wanted: tool == .portrait || !settings.portraitPeople.isEmpty)
        else { return }
        Task {
            let measured = await Background.editor { reading.measuringSplit(started.masks) }
            guard let split = splitMeasuring.finish(measured, ticket: started.ticket, into: masks.masks) else { return }
            masks = .found(split)
            if !settings.portraitPeople.isEmpty { pictureChanged() }
        }
    }
    /// The Detail tool's Lens Blur eye: the blur already there shown over the picture
    /// (`MaskOverlay.blurMap`), what's out of focus tinted, what's in focus dimmed.
    @Published var showBlurMap = false {
        didSet {
            guard showBlurMap != oldValue else { return }
            if showBlurMap { findMasks() }
            overlayChanged()
        }
    }
    /// The Light tool's Tones eye: Show Tone Map, what Shadows and Highlights do drawn over the
    /// picture (`ToneMapView`), following the sliders. Nil: hidden.
    @Published var toneMap: ToneMapView? {
        didSet {
            guard toneMap != oldValue else { return }
            // The Subject and people, where deepening holds back.
            if toneMap != nil { findMasks() }
            overlayChanged()
        }
    }
    /// The Selection strip under the list of masks is open (docs/MASKS-PLAN.md, Masks panel):
    /// its parts and their edges show, and the mask with them. Brush painting and selecting an
    /// object happen only while it's open; closing it ends selecting.
    @Published var selectionOpen = false {
        didSet {
            guard selectionOpen != oldValue else { return }
            showMask = selectionOpen
            pickedChanged()
        }
    }
    /// What Auto is doing now; nil when it isn't running.
    @Published private(set) var autoStage: String?
    var autoRunning: Bool { autoStage != nil }
    @Published private(set) var autoReport: AutoReport?

    @Published private(set) var stockThumbnails: [String: CGImage] = [:]
    @Published private(set) var customLooks: [CustomLookRef] = CustomLooks.shared.list()

    @Published var aspect = CropAspect.original
    @Published var cropPortrait = false

    @Published private(set) var conflict: Conflict?
    /// A recipe from a newer version of Lightsmith: shown, never written.
    @Published private(set) var readOnly = false

    private(set) var source: EditRenderer.Source? {
        didSet { shownRAW.set(source?.url) }
    }
    /// `source`'s RAW, readable from the RAW queue: a backing is made only for the photo shown.
    private let shownRAW = ShownRAW()
    private var engine: PhotoEngine? {
        // Another photo: the last one's whole frame (`prepareFullSize`, `Widening`) stops, and
        // what it held at full size goes (about 0.5 GB a photo, else paging through a day fills
        // `engines` and pushes out the neighbours). Off the main thread: it waits for a sharp
        // render under way.
        didSet {
            guard engine !== oldValue else { return }
            wantedEdit.withLock { $0 = nil }
            if let old = oldValue { DispatchQueue.global(qos: .utility).async { old.releaseDetail() } }
        }
    }
    /// The photo open and its neighbours, within about 2 GB.
    private let engines = PhotoEngines(memoryBudget: 2 << 30)
    /// A new edit of this photo: what Reset goes back to and the tabs' dots compare with.
    private(set) var fresh = EditSettings()
    private var analysis: EditAnalysis?
    /// The last exact picture of the edit as it is (no tint, not Before, not cropping): what's
    /// stored as the variant's preview on leaving.
    private var lastExact: LastExact?
    /// The last exact preview of the edit as it is: what's saved as the library preview, and what
    /// Claude's tools read instead of rendering again (`ToolSnapshot.shown`).
    private struct LastExact {
        let image: CGImage
        let settings: EditSettings
    }
    /// Bumped on each photo opened: work for an earlier one stops.
    private var generation = 0
    /// What `open` was last asked for, for `retry`.
    private var asked: (key: String, variant: UUID?)?
    private static let log = Logger(subsystem: "Lightsmith", category: "editor")
    /// The last sharp render asked for, to log what changed (zoom, pan, edit).
    private var detailAsked: (region: CGRect, settings: EditSettings)?

    /// What Claude's read-only tools see (`ClaudeTools`): the photo open, its edit, and its engine
    /// to render from, as they are now. Nil until a photo is open and ready.
    struct ToolSnapshot: @unchecked Sendable {
        /// The photo's library key: what Claude's access is allowed or refused for (`ClaudeAccess`),
        /// all its variants together.
        let key: String
        let name: String
        let variantName: String?
        let settings: EditSettings
        /// What Reset goes back to on this photo.
        let start: EditSettings
        let engine: PhotoEngine
        let analysis: EditAnalysis?
        let masks: EditMasks?
        /// The masks are still being found: an edit that needs them renders without them yet.
        let masksFinding: Bool
        /// The photo's masks are still being found, whether or not the edit needs them: its regions
        /// and people aren't known yet (`list_masks`, `list_people`, a change naming them).
        let masksPending: Bool
        let hasPeople: Bool
        /// The faces in Portrait's strip, largest first: Claude's people, by number (index + 1).
        let faces: [PortraitFace]
        let readOnly: Bool
        /// The long edge the preview decode is made at now: a whole-frame render up to this size
        /// comes from it, without reading the RAW again.
        let previewLongEdge: Double
        /// The editor's own exact preview of this edit, if it has one: the whole picture, as on
        /// screen. Read instead of rendering.
        let shown: CGImage?
        /// What became of Claude's last proposal on this photo.
        let proposal: ClaudeProposal.Outcome?
        /// The stocks Claude can choose (`stockChoices`).
        let stocks: [StockChoice]
    }

    var toolSnapshot: ToolSnapshot? {
        guard phase == .ready, let engine, let photo else { return nil }
        let shown = lastExact.flatMap { $0.settings == settings ? $0 : nil }
        return ToolSnapshot(key: photo.key, name: name, variantName: variantName, settings: settings, start: fresh, engine: engine,
                            analysis: analysis, masks: masks.masks, masksFinding: masks.isFinding && settings.needsMasks,
                            masksPending: masks.isFinding, hasPeople: photoHasPeople, faces: portraitFaces, readOnly: readOnly, previewLongEdge: previewLongEdge,
                            shown: shown?.image,
                            proposal: proposalOutcome(on: photo.key), stocks: stockChoices)
    }

    init(session: LibrarySession) {
        self.session = session
        // Refined stocks from another device: in the stock grid as the sync brings them.
        stocksWatch = session.$refinedStocksRevision
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.phase == .ready else { return }
                    Task { await self.refreshRefinedStocks() }
                }
            }
    }

    private var stocksWatch: AnyCancellable?

    // MARK: Opening and leaving

    /// Opens `variant` of `key` (nil: its main one). The photo open before saves itself first.
    func open(_ key: String, variant wanted: UUID? = nil) {
        guard let library = session.library else { return }
        if let photo, photo.key == key, wanted == nil || photo.id == wanted { return }
        leave()
        asked = (key, wanted)
        generation += 1
        let generation = self.generation
        phase = .loading
        photo = wanted.map { VariantRef(key: key, id: $0) }
        name = key
        resetPhotoState()
        let downloading: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in
                if self?.generation == generation { self?.downloadProgress = fraction }
            }
        }
        Task {
            do {
                let found = if let wanted { await library.variant(wanted, of: key) } else { await library.mainVariant(of: key) }
                guard generation == self.generation else { return }
                guard let variant = found, !variant.deleted else {
                    phase = .failed("This photo isn't in the Lightsmith Library any more.")
                    return
                }
                photo = VariantRef(key: key, id: variant.id)
                variantName = variant.name
                name = await library.item(key)?.original.fileName ?? key
                let raw = try await session.originalFile(for: key, holding: true, progress: downloading)
                guard generation == self.generation else { return }
                downloadProgress = nil
                let engines = self.engines, edge = fittedLongEdge
                let opened = try await Background.editorRAW { () -> Result<(PhotoEngine, EditSettings, [String]), Error> in
                    Result {
                        _ = StockLibrary.all
                        return try Self.engine(for: variant, raw: raw, in: engines, previewLongEdge: edge)
                    }
                }.get()
                guard generation == self.generation else { return }
                let (engine, start, notes) = opened
                // The photo's saved masks (docs/MASKS-PLAN.md M2): never measured again here.
                await library.useSavedMasks(of: key, in: engine.reading, versions: start.maskVersions,
                                            saving: !variant.isReadOnly)
                guard generation == self.generation else { return }
                self.engine = engine
                engine.heldDecodes = comparing ? 2 : 1
                source = engine.source
                fresh = start.cleared
                fresh.noise = engine.source.tunedNoise
                readOnly = variant.isReadOnly
                replaceEdit(EditSnapshot(settings: start, auto: variant.auto), saves: false)
                restoreHistory()
                watchOtherDevices(key: key)
                phase = .ready
                // A read-only variant says so in its "View only" pill (`EditorCanvas`), not here.
                if !notes.isEmpty { say(notes.joined(separator: " ")) }
                if tool == .masks || tool == .portrait { findMasks() }
                // Whether it has people (the Portrait tab): its saved masks' say, else people and
                // faces measured first, ahead of the other masks (which then reuse them). Below
                // anything on screen, and skipped if the photo's left before its turn.
                let reading = engine.reading, left = peopleCheckLeft
                Task {
                    let found = await Background.prime { !left.withLock { $0 } && reading.hasPeople }
                    guard generation == self.generation else { return }
                    photoHasPeople = found
                }
                // The Refinery open: its draft on this photo too.
                applyDraft()
                Task { await refreshRefinedStocks() }
                requestRender()
                refreshStudioProbe()
                // A backing made while this opened (its engine made before) goes under it now.
                if LibRawBacking.uses(raw), !engine.decodesBacking, LibRawBacking.backing(for: raw) != nil {
                    replaceEngine(raw)
                } else {
                    prepareBacking(raw)
                }
            } catch {
                guard generation == self.generation else { return }
                downloadProgress = nil
                phase = .failed(error.localizedDescription)
            }
        }
    }

    /// The settings a variant opens with on `source` (`EditSettings.prepareForEditing`), with a
    /// note for each change made to an edit from long ago.
    nonisolated static func start(_ variant: Variant, source: EditRenderer.Source) -> (EditSettings, [String]) {
        let (start, changes) = variant.opening(on: source)
        let notes = changes.map { change in
            switch change {
            case .beforeFilmStocks:
                return "Made before film stocks: it opens on Neutral, and Highlights, Shadows, Whites, Blacks and looks start again."
            case .madeOnStack:
                return "This edit was made on a burst stack: white balance and noise start again from the single photo."
            }
        }
        return (start, notes)
    }

    /// The engine for a variant's RAW (loaded ahead, or loaded now: blocking), and the settings
    /// it opens with.
    nonisolated private static func engine(for variant: Variant, raw: URL, in engines: PhotoEngines,
                                           previewLongEdge: Double) throws -> (PhotoEngine, EditSettings, [String]) {
        let engine = try engines.engine(for: raw, baseExposure: { start(variant, source: $0).0.baseExposure },
                                        previewLongEdge: previewLongEdge)
        let (settings, notes) = start(variant, source: engine.source)
        return (engine, settings, notes)
    }

    private func resetPhotoState() {
        autosaveTask?.cancel()
        thumbnailTask?.cancel()
        detailTask?.cancel()
        dropBefore()
        remoteWatch = nil
        engine?.heldDecodes = 1
        engine = nil
        source = nil
        picture.clear()
        lastExact = nil
        dismissProposal(.photoClosed)
        analysis = nil
        masks = .unknown
        masksTask = nil
        portraitPerson = nil
        splitMeasuring.reset()
        autoStage = nil
        autoReport = nil
        stockThumbnails = [:]
        thumbnailsFor = nil
        conflict = nil
        readOnly = false
        unsaved = false
        showingOriginal = false
        pickingNeutral = false
        selectingScopeRegion = false
        scopeRegion = nil
        showMask = false
        frameToolStart = nil
        frameTool = nil
        photoHasPeople = false
        peopleCheckLeft.withLock { $0 = true }
        peopleCheckLeft = OSAllocatedUnfairLock(initialState: false)
        message = nil
        variantName = nil
        downloadProgress = nil
        scopes.clear()
        history = EditHistory()
        refining = nil
        // A drag the last photo's overlay didn't see end (it went with the photo).
        strokes.reset()
        livePainting = nil
        activeControl = nil
        drawnFilesAsked = []
        selector = nil
        selecting = false
        matting = false
        selectingObject = nil
        selectionOpen = false
        unmattable = []
        matteWaiting = []
        finishedSelecting = nil
        removing = nil
        fills.reset()
    }

    /// Leaving the photo (another opened, or the editor closed), as the iPhone's editor closes:
    /// the change still waiting is written here first, then the edit as saved (cropped, no
    /// tint, exact; rendered now if the picture on screen isn't it) is stored as the variant's
    /// preview, and the store gets both with one flush. The Library's other previews wait for
    /// it (`LibrarySession.storingPreview`).
    func leave() {
        showSharpening = false
        guard let photo, phase == .ready else { return }
        // The Refinery's draft comes off (it goes on the next photo); this photo's edit as it was.
        takeDraftOff()
        saveHistory()
        autosaveTask?.cancel()
        guard !readOnly, conflict == nil, let library = session.library else { return }
        let edited = unsaved || hasChanges
        let edit = currentEdit, needsWrite = unsaved
        unsaved = false
        guard needsWrite || edited else { return }
        let shown = lastExact?.settings == edit.settings ? lastExact?.image : nil
        let engine = self.engine, masks = self.masks.masks, session = self.session
        session.storingPreview()
        Task {
            defer {
                session.previewStored()
                session.catchUpPreviews()
                Task { await library.flushOutbox() }
            }
            if needsWrite, await !write(edit, to: photo, in: library, flush: false) { return }
            session.changed()
            guard edited else { return }
            let picture = await Background.editor { () -> CGImage? in
                shown ?? engine?.render(PhotoEngine.RenderRequest(settings: edit.settings, masks: masks, scopes: false,
                                                                  interactive: false))?.image
            }
            guard let picture, let data = await Background.editor({ Self.previewData(picture) }) else { return }
            // Never over a newer edit's preview (the variant changed since).
            if (try? await library.storePreview(data, for: photo, version: LibraryCoding.hash(edit.settings),
                                                flush: false, onlyIfCurrent: true)) == true {
                session.changed()
            }
        }
    }

    /// ↵: the open mode's Done. Claude's proposal applied; a selection done (not while Vision's
    /// working on a click); Remove's marks removed; otherwise Crop or Remove done. False when
    /// none is open.
    func confirmMode() -> Bool {
        if proposal != nil { applyProposal(); return true }
        if isSelectingObject {
            if !selecting { doneSelecting() }
            return true
        }
        if hasMarked { removeMarked(); return true }
        guard frameTool != nil else { return false }
        finishTool(keep: true)
        return true
    }

    /// Esc: dismisses Claude's proposal; clears what's marked to remove, else cancels the tool
    /// that's on (Crop or Remove); ends selecting an object, the white-balance dropper or marking
    /// the scopes' area. False if none was on.
    func cancelMode() -> Bool {
        if proposal != nil { dismissProposal(); return true }
        if clearMarked() { return true }
        if isSelectingObject { cancelSelecting(); return true }
        // Remove's smart select under way: given up (what it finds dropped), not Remove.
        if selecting, frameTool == .remove, removing != nil {
            endStroke()
            strokes.forget()
            removing = RemovalDraft()
            return true
        }
        if frameTool != nil { finishTool(keep: false); return true }
        if pickingNeutral { pickingNeutral = false; return true }
        if pickingColor != nil { pickingColor = nil; return true }
        if selectingScopeRegion { selectingScopeRegion = false; return true }
        return false
    }

    /// Opens again `key`, if it's the photo that couldn't be opened (its original found, or
    /// arrived). Another key (asked while paging on) is left alone.
    func retry(_ key: String) {
        guard case .failed = phase, let asked, asked.key == key else { return }
        photo = nil
        open(asked.key, variant: asked.variant)
    }

    /// Writes the change still waiting now, rather than after autosave's pause (before an export).
    func saveNow() async {
        guard phase == .ready, !readOnly else { return }
        autosaveTask?.cancel()
        await writeVariant()
    }

    /// The editor closed: saves, and lets the photos it held go.
    func close() {
        leave()
        refinery = nil
        asked = nil
        generation += 1
        photo = nil
        phase = .idle
        resetPhotoState()
        engines.removeAll()
        preloading?.cancel()
    }

    /// The preview stored for the Library: the picture at the library's preview size (the
    /// Mac's picture can be several times that).
    nonisolated private static func previewData(_ image: CGImage) -> Data? {
        ImageLoading.thumbnail(of: image, maxPixelSize: LibraryKeeping.previewPixels).flatMap(LibraryKeeping.heic)
    }

    // MARK: Messages

    private var messageTimer: Task<Void, Never>?

    func say(_ text: String, error: Bool = false) {
        messageTimer?.cancel()
        message = Message(text: text, isError: error)
        guard !error else { return }
        let seconds = max(4, Double(text.split(separator: " ").count) / 3)
        messageTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.message = nil
        }
    }

    func dismissMessage() {
        messageTimer?.cancel()
        message = nil
    }

    // MARK: Undo and redo (`EditHistoryHosting`)

    /// The photo's undo history.
    var history = EditHistory()
    var replacing: EditReplacing?
    /// Each variant's history while Lightsmith runs, so going back to a photo keeps it.
    private var histories: [VariantRef: EditHistory] = [:]

    var canStep: Bool { phase == .ready }


    /// ⌘Z: while marking what to remove, its last tap or stroke taken back (it isn't in the edit
    /// yet); else the last step, a removal taken back whole. In the Refinery, back to the draft's
    /// first step at most (the history's floor): Cancel takes the draft off.
    func undo() {
        if undoMark() { return }
        guard refining == nil || !savingRefinery else { return }
        undoEdit()
    }

    func redo() { redoEdit() }

    var canUndo: Bool { canUndoMark || canUndoEdit }
    var canRedo: Bool { canRedoEdit }


    private func saveHistory() {
        guard let photo else { return }
        // A stroke under way ends first: the history never holds one half painted.
        endStroke()
        commit()
        histories[photo] = history
    }

    private func restoreHistory() {
        opened = currentEdit
        history = photo.flatMap { histories[$0] }?.reopened(at: currentEdit) ?? EditHistory(currentEdit)
    }

    /// The edit the photo opened with: Undo Changes goes back to it (`EditHistoryHosting`);
    /// leaving stores a new preview when it changed.
    var opened = EditSnapshot()

    // MARK: Editing

    /// A slider or wheel starts (`control`) or stops (nil) being dragged.
    func setDragging(_ control: UUID?) {
        activeControl = control
        guard control == nil else { return }
        if let (forPhoto, recipe) = pendingFromLibrary {
            pendingFromLibrary = nil
            if forPhoto == photo { takeFromLibrary(settings: recipe.settings, auto: recipe.auto) }
        }
        commit()
        refreshChanges()
        if unsaved { scheduleAutosave() }
        fillStale()
        requestRender()
        // The edit's sharp area was asked for by the drag's last change (`pictureChanged`);
        // Before's waits for the release.
        scheduleBeforeDetail(settle: .zero)
        scheduleThumbnails()
        refreshStudioProbe()
    }

    /// A click on the picture with the dropper armed; `point` normalized in the picture shown.
    func pickNeutral(at point: CGPoint) {
        pickingNeutral = false
        guard let source else { return }
        let decodedPoint = EditRenderer.decodedPoint(point, settings: settings, size: source.size, cropShown: !cropping)
        let current = settings, generation = self.generation
        say("Setting white balance…")
        Task {
            let wb = await Background.editorRAW { EditRenderer.neutralWhiteBalance(source, at: decodedPoint, settings: current) }
            guard generation == self.generation else { return }
            if let wb {
                settings.temperature = wb.temperature
                settings.tint = wb.tint
                dismissMessage()
            } else {
                say("Too dark or too bright there. Click something light grey or white.")
            }
        }
    }

    // MARK: Auto

    // MARK: Mark Auto Miss

    /// The sheet's request while it's up (the ⋯ menu, `AutoMissSheet`).
    @Published var autoMissRequest: AutoMissRequest?

    /// Auto ran on this edit and something moved since.
    var canMarkAutoMiss: Bool {
        phase == .ready && !readOnly && conflict == nil && photo != nil && autoBaseline.map { $0 != settings } == true
    }

    /// Opens the sheet on the edit as it is now.
    func askAutoMiss() {
        guard canMarkAutoMiss, let auto = autoBaseline, let photo, let library = session.library else { return }
        let fixed = settings, source = source
        Task {
            if let request = await AutoMissRequest.make(photo, auto: auto, fixed: fixed, source: source, library: library) {
                autoMissRequest = request
            } else {
                say("Nothing has changed since Auto")
            }
        }
    }

    /// Writes the sheet's answer (nil `counted`: removes the mark).
    func writeAutoMiss(_ request: AutoMissRequest, counted: [String]?, note: String) {
        guard let library = session.library else { return }
        Task {
            do {
                say(try await request.write(counted: counted, note: note, library: library))
            } catch {
                say("Couldn't mark it: \(error.localizedDescription)", error: true)
            }
        }
    }

    /// File › Export Auto Misses…: every marked edit in the library, and their originals (from Drive if need be)
    /// to a folder the owner picks (`AutoMissExport`), for Auto's report.
    static func exportAutoMisses(session: LibrarySession) {
        guard let library = session.library else { return }
        let panel = NSOpenPanel()
        (panel.canChooseDirectories, panel.canChooseFiles, panel.canCreateDirectories) = (true, false, true)
        panel.prompt = "Export"
        panel.message = "Choose a folder for the marked Auto misses and their originals"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        Task {
            let alert = NSAlert()
            do {
                // Originals in Google Drive come down, over cellular only as its setting allows.
                let done = try await AutoMissExport.write(library, original: { try? await session.originalFile(for: $0, asked: false) },
                                                          to: folder)
                alert.messageText = done.misses == 1 ? "1 Auto miss exported" : "\(done.misses) Auto misses exported"
                if done.withoutOriginal > 0 {
                    alert.informativeText = "\(done.withoutOriginal) without its original: it couldn't be fetched to this Mac."
                }
            } catch {
                alert.messageText = "Couldn't export the Auto misses"
                alert.informativeText = error.localizedDescription
            }
            alert.runModal()
        }
    }

    /// Auto (`AutoAdjust`) from the edit as it is, or Undo Auto right after it (`canUndoAuto`:
    /// the edit is still what Auto made, its step undone). Its values become the edit and its
    /// baseline, one step; ⌘Z undoes it too, and redo puts it back.
    func auto() {
        guard proposal == nil else { return }
        if undoAutoIfDue() { return }
        guard !autoRunning, phase == .ready, let source, let reading = engine?.reading else { return }
        let before = settings, generation = self.generation
        let finding = masksFound()
        autoStage = "Starting"
        let progress: AutoAdjust.Progress = { [weak self] stage in
            Task { @MainActor in
                if self?.autoRunning == true, self?.generation == generation { self?.autoStage = stage }
            }
        }
        Task {
            let t0 = Date()
            let solved = await Background.editor {
                Result { () throws -> AutoAdjust.Result in
                    progress("Analyzing…")
                    return try reading.solveAuto(from: before, progress: progress)
                }
            }
            let found = await finding?.value
            let result = await Background.editor { solved.map { r in found.map { r.withRegions($0, progress: progress) } ?? r } }
            guard generation == self.generation else { return }
            autoStage = nil
            let seconds = Date().timeIntervalSince(t0)
            switch result {
            case .success(let result):
                let report = { (applied: Bool) in
                    AutoReport(seconds: seconds,
                               scene: result.classes.filter { $0.value >= 0.05 }.sorted { $0.value > $1.value }
                                   .map { ($0.key.rawValue.capitalized, $0.value) },
                               changes: AutoAdjust.changes(from: before, to: result.settings,
                                                          asShot: (source.asShotTemperature, source.asShotTint)),
                               notes: result.notes, applied: applied)
                }
                guard settings == before else {
                    autoReport = report(false)
                    return
                }
                autoReport = report(true)
                applyAuto(result.settings)
                Self.log.notice("Auto on \(self.name, privacy: .public) in \(seconds, format: .fixed(precision: 2)) s")
            case .failure(let error):
                say("Auto didn't work on this photo.", error: true)
                Self.log.error("Auto failed on \(self.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: Copy and paste

    /// The open photo's edit as it is now, for ⌘C (docs/PRESETS-PLAN.md, B4): with its Auto
    /// baseline, its as-shot white balance and size. Nil until the photo has opened.
    func copiedEdit(camera: String?) -> CopiedEdit? {
        guard phase == .ready, let source else { return nil }
        endStroke()
        return CopiedEdit(settings: settings, auto: autoBaseline, source: source, camera: camera)
    }

    /// The open variant's recipe as written to the library from outside the editor (a paste,
    /// or undoing one): taken in as one undo step, so ⌘Z here takes it back. Not written again.
    /// Mid-drag it waits for the drag to end (`setDragging`). An edit not yet saved is in the
    /// undo step, not written over the library's.
    func takeFromLibrary(settings: EditSettings, auto: EditSettings?) {
        guard phase == .ready, !readOnly else { return }
        let pasted = EditSnapshot(settings: settings, auto: auto)
        guard !dragging else {
            pendingFromLibrary = (photo, pasted)
            return
        }
        pendingFromLibrary = nil
        endStroke()
        // Over the edit as saved, not the Refinery's draft, which goes back on after.
        takeDraftOff()
        defer { applyDraft() }
        autosaveTask?.cancel()
        unsaved = false
        step(to: pasted, kind: .fromLibrary, saves: false)
    }

    /// A recipe from the library that came mid-drag, for the photo then open.
    private var pendingFromLibrary: (photo: VariantRef?, recipe: EditSnapshot)?

    // MARK: Looks

    func importLook() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "cube") ?? .data]
        panel.message = "Choose a .cube LUT to use as a look."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let ref = try CustomLooks.shared.importCube(from: url)
            customLooksChanged()
            settings = StockChoice.custom(ref).applied(to: settings)
        } catch {
            say("Couldn't import \(url.lastPathComponent): \(error.localizedDescription)", error: true)
        }
    }

    func removeLook(_ ref: CustomLookRef) {
        CustomLooks.shared.remove(ref.id)
        customLooksChanged()
        if settings.look == ref { settings.look = nil }
    }

    private func customLooksChanged() {
        customLooks = CustomLooks.shared.list()
        thumbnailsFor = nil
        scheduleThumbnails()
    }

    var customLookMissing: Bool {
        guard let ref = settings.look else { return false }
        return !customLooks.contains(ref)
    }

    /// Every stock this Mac can choose, as the Stock tab lists them: the film stocks, refined
    /// stocks, then imported looks.
    var stockChoices: [StockChoice] {
        StockLibrary.all.map { StockChoice.stock($0.id) } + refinedStocks.map { StockChoice.refined($0.version) }
            + customLooks.map { StockChoice.custom($0) }
    }

    private var thumbnailsFor: EditSettings?
    private var thumbnailTask: Task<Void, Never>?

    /// The Stock tab's pictures: this photo through each stock, small, with the edit's other
    /// settings. Made while the tab is shown and the sliders are still.
    private func scheduleThumbnails() {
        guard tool == .stock, !dragging, phase == .ready, let engine else { return }
        var shared = settings
        (shared.stock, shared.look) = (StockLibrary.standardID, nil)
        let key = shared
        guard key != thumbnailsFor else { return }
        let choices = stockChoices
        let settle = stockThumbnails.isEmpty ? nil : Duration.milliseconds(300)
        thumbnailTask?.cancel()
        thumbnailTask = Task { [weak self] in
            if let settle { try? await Task.sleep(for: settle) }
            guard !Task.isCancelled else { return }
            let images = await Background.editor { engine.stockThumbnails(settings: key, choices: choices, longEdge: 240) }
            guard let self, !Task.isCancelled, self.engine === engine else { return }
            thumbnailsFor = key
            stockThumbnails = images
        }
    }

    // MARK: Crop

    func setAspect(_ a: CropAspect) {
        aspect = a
        if frameTool != .crop { startTool(.crop) }
        guard let source,
              let crop = a.centredCrop(imageSize: settings.orientedSize(source.size), portrait: cropPortrait) else { return }
        settings.shownCrop = crop
    }

    func swapCropOrientation() {
        cropPortrait.toggle()
        setAspect(aspect)
    }

    func rotateLeft() {
        settings.rotateLeft()
        if aspect.ratio != nil, aspect != .square { cropPortrait.toggle() }
    }

    func mirror() { settings.mirrorShown() }

    func syncAspect() {
        guard let source else { return }
        (aspect, cropPortrait) = CropAspect.matching(settings.shownCrop, imageSize: settings.orientedSize(source.size))
    }

    /// Normalized width / height the crop frame keeps, nil for free.
    func cropAspect(imageSize: CGSize) -> Double? {
        aspect.frameAspect(imageSize: imageSize, portrait: cropPortrait)
    }

    // MARK: Masks

    func findMasks() { _ = masksFound() }

    private var masksTask: Task<EditMasks?, Never>?

    private func masksFound() -> Task<EditMasks?, Never>? {
        if let masksTask { return masksTask }
        guard let reading = engine?.reading else { return nil }
        masks = .finding
        let generation = self.generation, key = photo?.key, library = session.library, readOnly = self.readOnly
        let versions = settings.maskVersions
        let task = Task { () -> EditMasks? in
            // The photo's saved masks (fetched if this Mac has no copies yet), else measured and
            // saved with it (every variant, device and export then uses them), used as saved.
            let measured: Result<EditMasks, Error>
            if let key, let library {
                do {
                    measured = .success(try await library.editorMasks(of: key, reading: reading, saving: !readOnly,
                                                                      versions: versions))
                } catch {
                    measured = .failure(error)
                }
            } else {
                measured = await Background.editor { Result { try reading.masks } }
            }
            guard generation == self.generation else { return nil }
            switch measured {
            case .failure(let error):
                masks = .failed(error.localizedDescription)
                if detailWaiting { scheduleDetail() }
                return nil
            case .success(let result):
                masks = .found(result)
                loadedMaskVersions = versions
                loadedRemovals = nil
                inHand = (versions, nil)
                pictureChanged()
                // An undo or redo while they loaded named other versions, or the edit has
                // removals: those masks, now.
                if settings.maskVersions != versions || settings.removalMasksKey != nil { reloadMasks() }
                return result
            }
        }
        masksTask = task
        return task
    }

    /// The mask versions the masks in hand are for, or being loaded for
    /// (`EditSettings.maskVersions`).
    private var loadedMaskVersions: [String: Int] = [:]

    /// The removals the masks were last asked for with (`EditSettings.removalMasksKey`).
    private var loadedRemovals: String?
    /// What the masks in hand are: the photo's at these mask versions, or measured with these
    /// removals (nil: none).
    private var inHand: (versions: [String: Int], removals: String?)?
    /// Masks being measured again with the edit's removals in: the mask list shows it's working.
    @Published private(set) var measuringRemovalMasks = false

    /// The edit names other masks than those asked for: other mask versions (an undo back to
    /// before a Regenerate, or a redo), or other removals (docs/REMOVE-PLAN.md, "Masks after a
    /// removal": a removed person out of People and the Subject). Saved ones at once; masks with
    /// removals not saved yet are measured once no fill is under way, the photo's until then.
    /// While the masks are still loading, they check when they're in (`masksFound`).
    private func reloadMasks() {
        guard masks.masks != nil, let key = photo?.key, let library = session.library, let source else { return }
        let s = settings, versions = s.maskVersions, removed = s.removalMasksKey
        loadedMaskVersions = versions
        loadedRemovals = removed
        // Never alongside LaMa: not while a fill's under way or more are waiting (a change of noise
        // reduction fills every removal again, each one's patch landing here); after the last.
        let measuring = removed != nil && filling == nil && fills.stale(in: s) == nil && !readOnly
        // Marked now, not in the task: the next fill (`fillStale`, later in this change) waits.
        if measuring { measuringRemovalMasks = true }
        let generation = self.generation
        Task {
            let found = await library.editMasks(of: key, settings: s, measuring: measuring, source: source)
            if measuring {
                measuringRemovalMasks = false
                // A fill that waited for them.
                fillStale()
            }
            guard generation == self.generation else { return }
            guard let found else {
                say("Couldn't load the masks this edit was made on.", error: true)
                return
            }
            guard settings.maskVersions == versions, settings.removalMasksKey == removed,
                  !(inHand?.versions == versions && inHand?.removals == found.removals) else { return }
            inHand = (versions, found.removals)
            masksTask = Task { found.masks }
            masks = .found(found.masks)
            pictureChanged()
        }
    }

    /// Masks with the edit's removals that waited for the fill under way: measured now.
    private func measureRemovalMasksIfDue() {
        guard settings.removalMasksKey != nil, inHand?.removals != settings.removalMasksKey, filling == nil else { return }
        reloadMasks()
    }

    private var overlay: MaskOverlay? {
        if frameTool == .remove {
            if let id = selectedRemoval {
                guard !comparing, !showingOriginal, let removal = settings.removals.first(where: { $0.id == id }) else { return nil }
                return MaskOverlay(outlining: removal)
            }
            guard canMarkRemoval, var marked = removing else { return nil }
            if let p = livePainting, p.layer == marked.id { marked.brush = p.brush }
            return marked.overlay
        }
        if tool == .detail { return showBlurMap ? .blurMap : nil }
        if tool == .light { return !comparing && !showingOriginal ? toneMap.map { .toneMap($0) } : nil }
        if tool == .portrait { return showPortrait && !comparing && !showingOriginal ? .portrait(person: portraitPerson) : nil }
        // A stroke under way shows on its mask's tint, Show Mask on or not: the picture takes it
        // when the stroke ends.
        var s = settings
        if let p = livePainting { s[brush: p.layer, selection: p.selection] = p.brush }
        guard showMask || livePainting != nil, tool == .masks, let item = s.listedMaskItem(selected: selectedMask) else { return nil }
        return MaskOverlay(item)
    }

    private func overlayChanged() { requestOverlay() }

    /// A stroke under way (`paintStroke`): its brush so far, shown in the overlay only. The edit
    /// takes it when the stroke ends (`endStroke`), so painting renders no picture.
    private var livePainting: (layer: UUID, selection: UUID, brush: MaskBrush)?

    /// The overlay drawn again over the picture (`PhotoEngine.renderOverlay`), as a layer of its
    /// own: or taken away when there's none.
    private func requestOverlay() {
        guard overlay != nil else { picture.showOverlay(nil); return }
        guard phase == .ready, engine != nil else { return }
        overlayLoop.setNeedsRender()
    }

    private lazy var overlayLoop = RenderLoop<(CGImage?, Int)>(
        makeJob: { [weak self] in self?.overlayJob() },
        deliver: { [weak self] in self?.overlayRendered($0.0, generation: $0.1) })

    private func overlayJob() -> RenderLoop<(CGImage?, Int)>.Job? {
        guard let engine, let overlay else { picture.showOverlay(nil); return nil }
        // From the decode held (none made for it): the picture's render decodes.
        let request = PhotoEngine.RenderRequest(settings: shownSettings, quality: .interactive, allowDecode: false,
                                                masks: masks.masks, overlay: overlay, scopes: false)
        let edge = previewLongEdge, generation = self.generation
        return {
            engine.previewLongEdge = edge
            return (engine.renderOverlay(request), generation)
        }
    }

    private func overlayRendered(_ image: CGImage?, generation: Int) {
        guard generation == self.generation else { return }
        guard overlay != nil else { return picture.showOverlay(nil) }
        // None when nothing's decoded yet: the picture's render asks again.
        if let image { picture.showOverlay(image) }
    }


    /// Whether the item can be adjusted (`MaskItem.isAvailable`).
    func isAvailable(_ item: MaskItem) -> Bool { item.isAvailable(in: masks.masks) }

    /// What the Masks list's + offers: the masks found in this photo. None until they're found.
    var addableRegions: [MaskRegion] { masks.masks?.addableRegions ?? [] }

    /// The Masks list's +: a new layer on the region's mask (People: the one there is), selected;
    /// a found one with the Selection strip closed (adjusting is next), a drawn one with it open
    /// (making it is): a gradient's handles out, a brush ready to paint, an object being
    /// selected (`adding`).
    func addMask(_ region: MaskRegion) {
        // From the list: a new object's Done and Cancel close the strip again.
        selectionOpen = false
        adding(region) {
            selectedMask = settings.addMaskItem(region)
            selectedSelection = selectedMask
            selectionOpen = region.isDrawn
        }
    }

    /// Adds a mask or selection of `region` (`add`): an object's being selected from the edit as
    /// it was before, and the Selection strip as it was (Done and Cancel go back to it).
    private func adding(_ region: MaskRegion, _ add: () -> Void) {
        let start = checkpoint(), wasOpen = selectionOpen
        add()
        if region == .selected { beginSelecting(from: start, stripWasOpen: wasOpen) }
    }

    /// The selection drawn on over the picture (docs/MASKS-PLAN.md M5 steps 2, 3): the picked
    /// selection of the selected mask, in the Masks tool, while its Selection strip is open; not
    /// while cropping, comparing or showing the original.
    private var drawnTarget: (layer: UUID, selection: MaskSelection)? {
        guard selectionOpen, !cropping, !comparing, !showingOriginal else { return nil }
        return picked
    }

    /// The selection the Masks tool has picked: the selected mask's whose Edge sliders show.
    private var picked: (layer: UUID, selection: MaskSelection)? {
        guard tool == .masks, !readOnly, let item = selectedItem else { return nil }
        return (item.id, edgeSelection(of: item))
    }

    /// What the Masks tool has picked may have changed (another tool, mask or selection, or the
    /// edit): an object being selected that isn't picked any more is done; a smart selection
    /// picked, not being selected, that wasn't matted (left before it was) is matted.
    private func pickedChanged() {
        let picked = self.picked
        if let s = selectingObject, !selectionOpen || picked?.layer != s.layer || picked?.selection.id != s.selection {
            finishSelecting()
        }
        if selectingObject == nil, let p = picked, let selected = p.selection.selected, selected.needsMatting,
           let file = selected.file, !unmattable.contains(file) {
            matte(p.layer, p.selection.id)
        }
        // A brush picked or put down: the overlay in its painting look, or back.
        requestOverlay()
    }

    /// The gradient whose handles show over the picture: `drawnTarget` when it's a gradient.
    var gradientHandles: (layer: UUID, selection: UUID, gradient: MaskGradient)? {
        drawnTarget.flatMap { t in t.selection.gradient.map { (t.layer, t.selection.id, $0) } }
    }

    /// A gradient moved by its handles (or its Feather).
    func setGradient(_ gradient: MaskGradient, layer: UUID, selection: UUID) {
        settings[gradient: layer, selection: selection] = gradient
    }

    /// The brush painted with over the picture (docs/MASKS-PLAN.md M5 step 3): `drawnTarget`
    /// when it's a brush.
    var brushTarget: (layer: UUID, selection: UUID, brush: MaskBrush)? {
        if frameTool == .remove {
            guard canMarkRemoval, filling == nil, removeMarking == .brush, let d = removing else { return nil }
            return (d.id, d.brushID, d.brush)
        }
        return drawnTarget.flatMap { t in t.selection.brush.map { (t.layer, t.selection.id, $0) } }
    }

    /// The brush's radius, a share of the picture's long edge, and how much of it fades out
    /// (0…1); remembered on this Mac.
    @Published var brushSize = UserDefaults.standard.object(forKey: "brushSize") as? Double ?? MaskBrush.sizeDefault {
        didSet { UserDefaults.standard.set(brushSize, forKey: "brushSize") }
    }
    @Published var brushFeather = UserDefaults.standard.object(forKey: "brushFeather") as? Double ?? MaskBrush.featherDefault {
        didSet { UserDefaults.standard.set(brushFeather, forKey: "brushFeather") }
    }
    /// The brush takes away rather than paints (the panel's Erase; ⌥ while painting flips it).
    @Published var brushErases = false

    /// [ and ] while a brush is ready to paint: its size a step smaller or larger (by a quarter,
    /// so small brushes step finely); with ⇧ ({ and }), its Feather by 0.1. False when no brush is.
    func stepBrush(larger: Bool, feather: Bool) -> Bool {
        guard brushTarget != nil else { return false }
        if feather {
            brushFeather = min(max(brushFeather + (larger ? 0.1 : -0.1), 0), 1)
        } else {
            let size = larger ? brushSize * 1.25 : brushSize / 1.25
            brushSize = min(max(size, MaskBrush.sizes.lowerBound), MaskBrush.sizes.upperBound)
        }
        return true
    }

    /// The brush's strokes: the one being painted, and the last one's canvas.
    private let strokes = BrushStrokes()
    /// Brush files being queued to the store (`LightsmithLibrary.saveDrawn`), in order: a write of
    /// the edit waits for them, so the store never has an edit before its brush's file.
    private var drawnSaving: Task<Void, Never>?
    /// Brush and selection files being asked of the library (`loadDrawn`): not asked again
    /// meanwhile.
    private var drawnFilesAsked: Set<String> = []

    /// Puts the edit's brushes' and smart selections' pixels that aren't here in `DrawnMasks`
    /// (docs/MASKS-PLAN.md M5 steps 3, 4), however the edit came (opened, undone, another device's), and renders again.
    private func loadDrawn() {
        let missing = settings.drawnFilesMissing.filter { !drawnFilesAsked.contains($0) }
        guard !missing.isEmpty, let key = photo?.key, let library = session.library else { return }
        drawnFilesAsked.formUnion(missing)
        let settings = self.settings, generation = self.generation
        Task {
            await library.loadDrawn(settings, of: key)
            // Asked again at the next change (the library fetches again only now and then).
            drawnFilesAsked.subtract(missing)
            if generation == self.generation, !Set(missing).isSubset(of: settings.drawnFilesMissing) {
                // The picture changed: the zoomed area and thumbnails too.
                pictureChanged()
                // A removal's area that came: it may be waiting to be filled again.
                fillStale()
            }
        }
    }

    /// A stroke starts at `point` (normalized in the decoded picture); `flip` (⌥) erases when
    /// the brush paints, and paints when it erases. The picture shows it as it's painted; it's
    /// one undo step, saved as the brush's new file when it ends (`endStroke`).
    func beginStroke(at point: CGPoint, flip: Bool) {
        guard let target = brushTarget, let source, let key = photo?.key else { return }
        guard strokes.begin(target.brush, key: key, layer: target.layer, selection: target.selection, decodedSize: source.size,
                            size: brushSize, feather: brushFeather, erase: brushErases != flip) else {
            if !strokes.isPainting { say("This brush's strokes aren't on this Mac yet.", error: true) }
            return
        }
        if removing?.id == target.layer { markStep() }
        setDragging(UUID())
        paintStroke(to: point)
    }

    /// The panel's Undo and Redo Stroke: the picked brush's strokes, one at a time (⌘Z undoes
    /// any step, a stroke among them).
    var canUndoStroke: Bool { brushTarget.map { strokes.canUndo($0.brush, layer: $0.layer, selection: $0.selection) } ?? false }
    var canRedoStroke: Bool { brushTarget.map { strokes.canRedo($0.brush, layer: $0.layer, selection: $0.selection) } ?? false }

    func undoStroke() { stepStroke(strokes.undo) }
    func redoStroke() { stepStroke(strokes.redo) }

    private func stepStroke(_ step: (MaskBrush?, UUID, UUID) -> MaskBrush?) {
        guard let t = brushTarget, let brush = step(t.brush, t.layer, t.selection) else { return }
        setBrush(brush, layer: t.layer, selection: t.selection)
    }

    /// The stroke on to `point`.
    func paintStroke(to point: CGPoint) {
        guard let p = strokes.paint(to: point) else { return }
        livePainting = p
        requestOverlay()
    }

    /// A brush's pixels changed: a mask's part's, or the removal being marked's.
    private func setBrush(_ brush: MaskBrush, layer: UUID, selection: UUID) {
        if removing?.id == layer {
            removing?.brush = brush
        } else {
            settings[brush: layer, selection: selection] = brush
        }
    }

    /// The stroke ends (the pointer's up, or the brush is going away: another tool, undo, the
    /// photo left): its pixels become the brush's new file, kept with the photo it was painted
    /// on and sent to the store ahead of the edit that refers to it (`drawnSaving`).
    func endStroke() {
        guard let ended = strokes.end() else { return }
        livePainting = nil
        if let (brush, png) = ended.kept {
            if let png, let file = brush.file { saveDrawn(file, png: png, of: ended.key) }
            setBrush(brush, layer: ended.layer, selection: ended.selection)
        } else {
            say("Couldn't keep the stroke.", error: true)
            requestOverlay()
        }
        setDragging(nil)
    }

    /// A brush's or smart selection's new file, kept with the photo it was made on and sent to the
    /// store ahead of the edit that refers to it (`drawnSaving`).
    private func saveDrawn(_ file: MaskFile, png: Data, of key: String) {
        queueSave { await $0.saveDrawn(file, png: png, of: key) }
    }

    /// Files of the photo sent to the store in order, ahead of the edits that refer to them
    /// (`drawnSaving`).
    private func queueSave(_ save: @escaping @Sendable (LightsmithLibrary) async -> Void) {
        guard let library = session.library else { return }
        let before = drawnSaving
        drawnSaving = Task {
            await before?.value
            await save(library)
        }
    }

    // MARK: Smart select

    /// Whether this Mac can make smart selections (Vision's iterative segmentation, macOS 27).
    var canSmartSelect: Bool {
        #if compiler(>=6.4)
        if #available(macOS 27, *) { return true }
        #endif
        return false
    }

    /// Selecting an object over the picture (docs/MASKS-PLAN.md M5 step 4): the smart selection
    /// being made, and the edit as it was before it began (Cancel goes back to it).
    private struct Selecting {
        let layer: UUID
        let selection: UUID
        let start: EditHistory
        /// Whether the Selection strip was open before: Done and Cancel put it back (a new object's
        /// mask from the list closes it: adjusting is next).
        let stripWasOpen: Bool
        let id = UUID()
    }
    @Published private var selectingObject: Selecting? {
        // Each selecting starts with Add.
        didSet { if selectingObject?.id != oldValue?.id { selectSubtracts = false } }
    }
    /// Whether an object's being selected over the picture: the bar over it shows, clicks and
    /// strokes select.
    var isSelectingObject: Bool { selectingObject != nil }
    /// Clicks and strokes leave out of the selection (Subtract), rather than add (Add).
    @Published var selectSubtracts = false

    /// The smart selection selected over the picture: the one being selected, while it's still
    /// `drawnTarget`.
    var selectTarget: (layer: UUID, selection: UUID, selected: MaskSelected)? {
        if frameTool == .remove {
            guard canMarkRemoval, filling == nil, removeMarking == .object, let d = removing else { return nil }
            return (d.id, d.id, d.selected)
        }
        guard let s = selectingObject, let t = drawnTarget, t.layer == s.layer, t.selection.id == s.selection,
              let selected = t.selection.selected else { return nil }
        return (t.layer, t.selection.id, selected)
    }

    /// Vision asked: the next click waits.
    @Published private(set) var selecting = false
    /// The selection being matted.
    @Published private(set) var matting = false
    /// Whether Vision's model has been loaded since Lightsmith opened (the first select waits for it).
    @Published private(set) var selectModelLoaded = false
    /// Smart select over this photo (a `SmartSelector`), made at its first click.
    private var selector: AnyObject?
    /// Selections whose matting failed on this photo: not tried again each time it's picked.
    private var unmattable: Set<MaskFile> = []
    /// Selections to matte once the one being matted is (`matte`), in turn.
    private var matteWaiting: [(layer: UUID, selection: UUID)] = []
    /// The selecting last finished (Done, or another mask picked): what Vision was still working
    /// on for it is kept, then matted (`select`).
    private var finishedSelecting: UUID?

    /// Starts selecting the smart selection picked, from the edit as it was at `start`: before
    /// it was added, when it's new.
    private func beginSelecting(from start: EditHistory, stripWasOpen: Bool) {
        guard canSmartSelect, let p = picked, p.selection.selected != nil else { return }
        selectionOpen = true
        selectingObject = Selecting(layer: p.layer, selection: p.selection.id, start: start, stripWasOpen: stripWasOpen)
    }

    /// The picked smart selection selected again over the picture.
    func selectAgain() { beginSelecting(from: checkpoint(), stripWasOpen: selectionOpen) }

    /// Done selecting: its edge refined now (`MaskSelected.matted`).
    func finishSelecting() {
        guard let s = selectingObject else { return }
        selectingObject = nil
        finishedSelecting = s.id
        matte(s.layer, s.selection)
    }

    /// Done over the picture (its bar, ↵): selecting finished, the Selection strip as it was
    /// before.
    func doneSelecting() {
        guard let s = selectingObject else { return }
        finishSelecting()
        selectionOpen = s.stripWasOpen
    }

    /// Selecting given up: the edit as it was before it began, the steps since gone (a new
    /// selection with its mask, when the mask was made for it).
    func cancelSelecting() {
        guard let s = selectingObject else { return }
        selectingObject = nil
        rollBack(to: s.start)
        if selectedItem == nil { selectedMask = nil }
        selectionOpen = s.stripWasOpen
    }

    /// A click on the picture at `point` (normalized in the decoded picture): the first selects
    /// what's there; then it adds to the last object, or with Subtract (or ⌥) leaves out what's
    /// there.
    func selectTap(at point: CGPoint, subtracting: Bool) {
        guard let target = selectTarget, !(subtracting && target.selected.isEmpty) else { return }
        select(target.selected.adding(.init(point, included: !subtracting)), layer: target.layer, selection: target.selection)
    }

    /// A stroke painted on the picture (normalized in the decoded picture), over an object or
    /// around it: the object added, or with Subtract (or ⌥) what it's over left out.
    func selectStroke(_ stroke: MaskSelected.Stroke, subtracting: Bool) {
        guard let target = selectTarget, !(subtracting && target.selected.isEmpty) else { return }
        select(target.selected.adding(stroke, included: !subtracting), layer: target.layer, selection: target.selection)
    }

    /// The selection being made emptied (one step): the next click or stroke starts it again.
    func startSelectionOver() {
        guard let target = selectTarget, !target.selected.isEmpty, !selecting else { return }
        setSelected(MaskSelected(), layer: target.layer, selection: target.selection)
        selectSubtracts = false
    }

    /// Asks Vision for `next` (`SmartSelector`, made at the first click from the photo's reference
    /// decode) and puts what it selected in the edit as one undo step, its file kept with the
    /// photo. Kept if selecting finished meanwhile (then matted), dropped if it was given up.
    private func select(_ next: MaskSelected, layer: UUID, selection: UUID) {
        #if compiler(>=6.4)
        guard #available(macOS 27, *), !selecting, let session = selectingObject?.id ?? removing?.id, let reading = engine?.reading,
              let key = photo?.key else { return }
        selecting = true
        let generation = self.generation
        Task {
            defer { if generation == self.generation { selecting = false } }
            do {
                let selector: SmartSelector
                if let kept = self.selector as? SmartSelector {
                    selector = kept
                } else {
                    let picture = try await Background.editor { Result { try reading.picture } }.get()
                    selector = SmartSelector(picture: picture)
                    if generation == self.generation { self.selector = selector }
                }
                let plane = try await selector.select(next)
                selectModelLoaded = true
                let live = selectingObject?.id == session || removing?.id == session
                guard generation == self.generation, live || finishedSelecting == session else { return }
                var made = next
                // Encoded off the main thread.
                if let plane, let (file, png) = await Task.detached(operation: { DrawnMasks.shared.keep(plane) }).value {
                    made.file = file
                    if let png { saveDrawn(file, png: png, of: key) }
                }
                setSelected(made, layer: layer, selection: selection)
                if !live { matte(layer, selection) }
            } catch {
                Self.log.error("Smart select failed: \(error.localizedDescription, privacy: .public)")
                if generation == self.generation { say("Couldn't select: \(error.localizedDescription)", error: true) }
            }
        }
        #endif
    }

    /// The selection's matte, made off the main thread and put in the edit as part of the step
    /// that made the selection (not one of its own), unless it's changed meanwhile.
    private func matte(_ layer: UUID, _ selection: UUID) {
        guard !matting else {
            if !matteWaiting.contains(where: { $0 == (layer, selection) }) { matteWaiting.append((layer, selection)) }
            return
        }
        guard let source, let key = photo?.key, let selected = settings[selected: layer, selection: selection],
              selected.needsMatting, let file = selected.file else { return }
        matting = true
        let generation = self.generation
        Task {
            // Kept (encoded) there too.
            let made = await Background.editor { Result { try MaskSelected.matted(file, source: source).flatMap { DrawnMasks.shared.keep($0) } } }
            guard generation == self.generation else { return }
            matting = false
            // Then those that waited (each matted only if it still needs it).
            defer {
                let waiting = matteWaiting
                matteWaiting = []
                for w in waiting { matte(w.layer, w.selection) }
            }
            switch made {
            case .success(let (matted, png)?):
                // Selected again meanwhile: that matted instead.
                guard var selected = settings[selected: layer, selection: selection], selected.file == file else {
                    matte(layer, selection)
                    return
                }
                if let png { saveDrawn(matted, png: png, of: key) }
                selected.matted = matted
                var s = settings
                s[selected: layer, selection: selection] = selected
                applyResult(s)
            case .success(nil):
                unmattable.insert(file)
            case .failure(let error):
                unmattable.insert(file)
                Self.log.error("Matting the selection failed: \(error.localizedDescription, privacy: .public)")
                say("Couldn't refine the selection's edge: \(error.localizedDescription)", error: true)
            }
        }
    }

    /// A smart selection changed: a mask's part's, or the removal being marked's object.
    private func setSelected(_ selected: MaskSelected, layer: UUID, selection: UUID) {
        if removing?.id == layer {
            markStep()
            removing?.selected = selected
        } else {
            settings[selected: layer, selection: selection] = selected
        }
    }

    func invertMask(_ item: MaskItem) { settings.toggleInverted(id: item.id) }

    func duplicateMask(_ item: MaskItem) {
        if let id = settings.duplicateLayer(id: item.id) { selectedMask = id }
    }

    func renameMask(_ item: MaskItem, to name: String) { settings.renameLayer(id: item.id, to: name) }

    func deleteMask(_ item: MaskItem) {
        settings.removeMaskItem(item)
        selectedMask = nil
    }

    /// The selected mask's selection the Edge sliders follow: `selectedSelection` when the mask
    /// has it, else its first.
    func edgeSelection(of item: MaskItem) -> MaskSelection {
        item.selection(id: selectedSelection)
    }

    /// Adds a selection on the region's mask to the item (added or subtracted), and selects it.
    func addSelection(_ region: MaskRegion, mode: MaskSelection.Mode, to item: MaskItem) {
        adding(region) {
            if let id = settings.addSelection(region, mode: mode, toLayer: item.id) { selectedSelection = id }
        }
    }

    func removeSelection(_ selection: MaskSelection, from item: MaskItem) {
        settings.removeSelection(id: selection.id, fromLayer: item.id)
    }

    func setSelectionMode(_ mode: MaskSelection.Mode, of selection: MaskSelection, in item: MaskItem) {
        settings.setSelectionMode(mode, id: selection.id, inLayer: item.id)
    }

    func invertSelection(_ selection: MaskSelection, in item: MaskItem) {
        settings.toggleSelectionInverted(id: selection.id, inLayer: item.id)
    }

    // MARK: Remove

    /// What the Remove tool is marking: while it's on, on an editable photo, with no removal
    /// selected in its list, clicks and strokes on the picture mark.
    @Published private var removing: RemovalDraft? {
        didSet {
            guard removing != oldValue else { return }
            // Each area marked starts with Add, and with no steps to undo.
            if removing?.id != oldValue?.id { selectSubtracts = false; brushErases = false; markSteps = [] }
            overlayChanged()
        }
    }
    /// Whether the Remove tool is marking: its bar over the picture.
    var isRemoving: Bool { removing != nil }
    @Published var removeMarking = RemoveMarking.object {
        didSet { if removeMarking != oldValue { endStroke(); overlayChanged() } }
    }
    /// The removals' fills, one at a time (`RemovalFills`).
    private lazy var fills: RemovalFills = {
        let fills = RemovalFills()
        fills.willChange = { [weak self] in self?.objectWillChange.send() }
        fills.ended = { [weak self] in self?.fillStale(); self?.measureRemovalMasksIfDue() }
        fills.log = { Self.log.info("\($0, privacy: .public)") }
        return fills
    }()
    /// The removal being filled (a new one: its draft's id).
    var filling: UUID? { fills.filling }

    /// Whether marking shows over the picture: not comparing or showing the original.
    private var canMarkRemoval: Bool { removing != nil && !comparing && !showingOriginal }

    /// The removal selected in Remove's list: its area outlined over the picture, and marking
    /// paused (what was marked dropped). Nil (＋) marks a new one.
    @Published var selectedRemoval: UUID? {
        didSet {
            guard selectedRemoval != oldValue else { return }
            if selectedRemoval != nil { endRemoving() } else if frameTool == .remove { beginRemoving() }
            overlayChanged()
        }
    }

    /// Each removal's share of the photo as its row shows it, by its area's file: read from its
    /// pixels once.
    private var removalCoverage: [MaskFile: String] = [:]
    func coverageText(_ removal: Removal) -> String {
        if let known = removalCoverage[removal.area] { return known }
        let text = removal.coverageText
        if !text.isEmpty { removalCoverage[removal.area] = text }
        return text
    }

    /// Whether anything's marked to remove.
    var hasMarked: Bool { !(removing?.isEmpty ?? true) }

    /// Remove started, or ＋ in its list: marking, Object first where this Mac can select.
    private func beginRemoving() {
        guard removing == nil, phase == .ready, !readOnly else { return }
        removeMarking = canSmartSelect ? .object : .brush
        removing = RemovalDraft()
    }

    /// Remove ended, or a removal selected: marking ends, what's marked and not removed dropped.
    private func endRemoving() {
        guard removing != nil else { return }
        endStroke()
        strokes.forget()
        removing = nil
    }

    /// What was marked before each tap, stroke or brush stroke since the area began, the last
    /// last: Undo steps back through them.
    private var markSteps: [RemovalDraft] = []

    /// What's marked now kept as a step to come back to (before a selection or stroke changes it).
    private func markStep() {
        if let r = removing { markSteps.append(r) }
    }

    /// Whether Undo would take back a step of the marking.
    var canUndoMark: Bool { !markSteps.isEmpty && !selecting }

    /// The marking's last step taken back. False if there's none.
    @discardableResult
    func undoMark() -> Bool {
        guard canUndoMark, let previous = markSteps.popLast() else { return false }
        endStroke()
        removing = previous
        return true
    }

    /// What's marked cleared (Esc), to mark again. False if nothing was.
    @discardableResult
    func clearMarked() -> Bool {
        guard hasMarked, !selecting else { return false }
        endStroke()
        strokes.forget()
        removing = RemovalDraft()
        return true
    }

    /// Remove (the bar's, ↵): what's marked filled (`RemovalFills`), then a removal in the edit,
    /// one undo step; marking starts again.
    func removeMarked() {
        guard let draft = removing, !draft.isEmpty, !selecting, !measuringRemovalMasks, let source, let key = photo?.key else { return }
        fills.fillNew(draft, source: source, settings: settings, done: { [weak self] filled in
            guard let self, let area = filled.area else { return }
            if let png = area.png { saveDrawn(area.file, png: png, of: key) }
            queueSave { await $0.saveRemoval(filled.made, of: key) }
            settings.removals.append(Removal(kind: draft.kind, area: area.file, patch: filled.made.patch))
            if removing == draft { removing = RemovalDraft() }
        }, failed: fillFailed)
    }

    /// The list's eye: shown, or kept but not rendered.
    func toggleShown(_ removal: Removal) { settings.toggleRemovalShown(id: removal.id) }

    /// The list's ✕.
    func deleteRemoval(_ removal: Removal) {
        if selectedRemoval == removal.id { selectedRemoval = nil }
        settings.deleteRemoval(id: removal.id)
    }

    /// Fill Again: its area filled anew over the picture as it is now (the removals before it
    /// in), one undo step.
    func fillAgain(_ removal: Removal) { refill(removal, .again) }

    /// Removals filled at noise reduction other than the edit's (docs/REMOVE-PLAN.md: the fill
    /// keeps the noise it was made with) filled again, one at a time, once nothing's dragged.
    private func fillStale() {
        guard phase == .ready, !readOnly, !dragging, !measuringRemovalMasks, let stale = fills.stale(in: settings) else { return }
        refill(stale, .noise)
    }

    /// `removal` filled again. For noise reduction, part of the step that changed it, not one of
    /// its own, so undoing that brings back the fill made for it.
    private func refill(_ removal: Removal, _ why: RemovalFills.Why) {
        guard !measuringRemovalMasks, let source, let key = photo?.key else { return }
        let noise = settings.noise
        fills.fillAgain(removal, why, source: source, settings: settings, done: { [weak self] filled in
            guard let self, why != .noise || settings.noise == noise else { return }
            queueSave { await $0.saveRemoval(filled.made, of: key) }
            var s = settings
            s.setRemovalPatch(filled.made.patch, id: removal.id)
            if why == .noise { applyResult(s) } else { settings = s }
        }, failed: fillFailed)
    }

    private func fillFailed(_ error: Error) {
        Self.log.error("Removal fill failed: \(error.localizedDescription, privacy: .public)")
        say("Couldn't remove it: \(error.localizedDescription)", error: true)
    }

    // MARK: Preview size and zoom

    /// The photo area's size in pixels (the canvas reports it).
    private var viewPixels = CGSize(width: 2400, height: 1600)
    /// The part of the picture on screen (normalized); the scopes measure only this, unless
    /// they have an area of their own (`scopeRegion`).
    private var visible = PhotoEngine.wholePicture

    func setViewPixels(_ size: CGSize, canvas: CGSize) {
        canvasPixels = canvas
        guard size.width > 1, size.height > 1, size != viewPixels else { return }
        viewPixels = size
        requestRender()
    }
    /// The whole canvas in pixels, margins too: zoomed in, the picture fills it, so the sharp
    /// area is rendered for this (at 100 %, full size). `viewPixels` (inside the margins) asked
    /// for 0.87 of full size (Dec 14), missing the frame held at full size.
    private var canvasPixels = CGSize(width: 2400, height: 1600)

    func setVisibleRect(_ rect: CGRect) {
        guard rect != visible else { return }
        let measured = scopeTarget, edge = previewLongEdge, zooming = rect.size != visible.size
        visible = rect
        // Panning or zooming: the sharp area was made for the view that was, and its edges show
        // against the softer preview as the view moves. A new one comes when the view settles.
        dropDetail()
        dropBeforeDetail()
        // The picture is the same: rendered again only if the scopes measure the view (a pan's
        // once it's still, `holdSettle`: measuring every move made panning choppy), or zoomed in
        // or out past where the preview's size changes (`previewLongEdge`).
        scopeSettleTask?.cancel()
        if zooming || previewLongEdge != edge {
            requestRender()
        } else if scopeTarget != measured {
            scopeSettleTask = Task { [weak self] in
                try? await Task.sleep(for: Self.holdSettle)
                guard !Task.isCancelled, let self, self.visible == rect else { return }
                self.requestRender()
            }
        }
        // A click zooms in one step: at once. A pan waits until it's still (`holdSettle`).
        scheduleDetail(settle: zooming ? .zero : Self.holdSettle)
    }

    /// The sharp zoomed area is stale: gone at once, along with any render of it under way.
    private func dropDetail() {
        latestDetail.set(latestDetail.get() + 1)
        detailTask?.cancel()
        picture.clearDetail()
    }

    /// The preview decode's long edge for the picture shown: `fittedLongEdge`, and zoomed in,
    /// over half size whatever the window (`Source.zoomedPreviewLongEdge`).
    private var previewLongEdge: Double { isZoomedIn ? zoomedPreviewEdge : min(fittedLongEdge, fullLongEdge) }

    /// The preview's long edge zoomed in: over half size whatever the window, never under the
    /// fitted size.
    private var zoomedPreviewEdge: Double {
        min(max(fittedLongEdge, source?.zoomedPreviewLongEdge ?? 0), fullLongEdge)
    }
    private var fullLongEdge: Double { source.map { Double(max($0.size.width, $0.size.height)) } ?? 8000 }

    /// The preview decode's long edge as the photo fits the view, in steps of 256 px so resizing
    /// the window doesn't decode again at every step: what photos opening or loaded ahead decode
    /// at (zoom is the open photo's).
    private var fittedLongEdge: Double {
        var pictureSize = source.map { settings.orientedSize($0.size) } ?? CGSize(width: 3, height: 2)
        if pictureSize.width <= 0 || pictureSize.height <= 0 { pictureSize = CGSize(width: 3, height: 2) }
        let k = min(viewPixels.width / pictureSize.width, viewPixels.height / pictureSize.height)
        let long = max(pictureSize.width, pictureSize.height) * k
        let stepped = (long / 256).rounded(.up) * 256
        let full = source.map { Double(max($0.size.width, $0.size.height)) } ?? 8000
        return min(max(stepped, EditAnalysis.decodeLongEdge), full)
    }

    // MARK: Rendering

    private func pictureChanged() {
        updateBefore()
        dropDetail()
        dropStaleBeforeDetail()
        requestRender()
        // Mid-drag, the sharp area comes once the control is held still (`holdSettle`).
        scheduleDetail(settle: dragging ? Self.holdSettle : .zero)
        if !dragging { scheduleThumbnails() }
    }

    private func requestRender() {
        guard phase == .ready, engine != nil else { return }
        renderLoop.setNeedsRender()
        scheduleBefore()
        requestOverlay()
    }

    private lazy var renderLoop = RenderLoop<(PhotoEngine.RenderResult?, PhotoEngine.RenderRequest, Int)>(
        makeJob: { [weak self] in self?.renderJob() },
        deliver: { [weak self] in self?.rendered($0.0, request: $0.1, generation: $0.2) })

    /// The picture is an edit as it renders: not Before, not uncropped for cropping. Only then is
    /// a zoomed render drawn over it (Claude's proposal too, to judge it at 100 %). A mask's tint
    /// is a layer apart (`overlay`), over the picture and its sharp area.
    private var showsRenderedEdit: Bool { !cropping && !showingOriginal && !showsRange }
    /// The edit as it is, not Claude's proposal either: only then is the picture kept as the
    /// Library's preview and Claude's view of the edit.
    private var showsEditAsIs: Bool { showsRenderedEdit && !showsProposal }

    /// What the picture shows now: the edit, or Before; uncropped while cropping.
    private var shownSettings: EditSettings {
        var s = showingOriginal ? beforeSettings : settings
        if showsRange {
            // In the Refinery, the draft's ranges in the photo's half, on the picture as they get it.
            if refinery != nil { s = beforeStudio; s.colorStudio = studio.forPhoto }
            // The photo's ranges or the mask's (shown inside it); a range turned off too (the
            // editor shows enabled ranges only).
            let path = editStudio
            if let id = selectedRange { s[keyPath: path][range: id]?.isEnabled = true }
            s[keyPath: path].showing = selectedRange
        }
        if cropping { s.crop = .full }
        if showsProposal, let proposal { s = proposal.plan.apply(to: s, excluding: proposalExcluded).settings }
        return s
    }

    /// The strip's faces where the picture shows them now: on Claude's proposal (which may crop
    /// or straighten it) while it's shown. Their crops on the proposal's cards.
    var shownFaces: [PortraitFace] { portraitFaces(on: shownSettings) }

    private func renderJob() -> RenderLoop<(PhotoEngine.RenderResult?, PhotoEngine.RenderRequest, Int)>.Job? {
        guard let engine else { return nil }
        let allowDecode = !dragging
        let request = PhotoEngine.RenderRequest(
            settings: shownSettings, quality: allowDecode ? .exact : .interactive, allowDecode: allowDecode,
            masks: masks.masks, scopeRegion: scopeTarget, scopeZoom: scopeZoom, scopes: showScopes,
            sharpeningMap: showsSharpeningMap)
        let edge = previewLongEdge, generation = self.generation, zoomed = isZoomedIn
        return {
            engine.previewLongEdge = edge
            let started = ContinuousClock.now
            let result = engine.render(request)
            MacRenderLog.write("render \(request.quality) \(PhotoEngine.ms(since: started)) ms (\(result?.timing ?? "none")) "
                               + "preview \(Int(edge)) px\(zoomed ? " (zoomed)" : "")")
            return (result, request, generation)
        }
    }

    private func rendered(_ result: PhotoEngine.RenderResult?, request: PhotoEngine.RenderRequest, generation: Int) {
        guard generation == self.generation else { return }
        guard let result else { return }
        analysis = result.analysis
        picture.show(result.image)
        // The first picture of a decode: the overlay can be made from it now.
        if picture.overlay == nil { requestOverlay() }
        // Not over the zoomed render's sharper measure of the same thing, if that came first.
        let sharper = picture.detail != nil && sharpScopes.map {
            $0.area == request.scopeRegion && $0.settings == request.settings && $0.zoom == request.scopeZoom
        } == true
        if request.scopes, !sharper { scopes.set(vector: result.vectorTrace, waveform: result.waveformTrace, histogram: result.histogram) }
        if request.quality == .exact, request.settings == settings, showsEditAsIs, !request.sharpeningMap {
            lastExact = LastExact(image: result.image, settings: settings)
            prepareFullSize()
        }
        if detailWaiting, Self.analysisFits(result.analysis, settings) {
            detailWaiting = false
            scheduleDetail()
        }
        engines.trim()
        preloadNeighbours()
    }

    // MARK: Zoomed in

    private var detailTask: Task<Void, Never>?
    /// The zoomed render wanted now, readable from the render queue.
    private let latestDetail = LatestGeneration()
    private var detailWaiting = false
    /// What the zoomed render's scopes last measured (area and edit): a preview render of the
    /// same, landing after it, doesn't replace them with its coarser measure.
    private var sharpScopes: (area: CGRect, settings: EditSettings, zoom: Double)?

    /// How long zoom and pan, or a dragged control, are still before the sharp area is rendered:
    /// the mouse may still be down (Capture One's way). Each move before then starts it again.
    static let holdSettle = Duration.milliseconds(100)
    /// A pan's scopes, measured once the view is still (`setVisibleRect`).
    private var scopeSettleTask: Task<Void, Never>?
    /// How long the sharp area stays as it is before the whole frame is held (`Widening`): it
    /// takes the RAW queue a few hundred ms, which a pan or edit straight after shouldn't wait for.
    static let widenSettle = Duration.milliseconds(300)

    /// Once zoom and pan (or a dragged control) have been still a moment, renders the visible area
    /// from the full RAW.
    private func scheduleDetail(settle: Duration = holdSettle) {
        scheduleBeforeDetail(settle: settle)
        detailTask?.cancel()
        detailWaiting = false
        // The proposal's edit while it's shown; otherwise the edit (cropping keeps the whole
        // frame held: it's the same edit).
        let s = showsProposal ? shownSettings : settings
        let wanted = WantedEdit(engine: engine.map(ObjectIdentifier.init), settings: s)
        wantedEdit.withLock { $0 = wanted }
        guard isZoomedIn, showsRenderedEdit, let engine else { return }
        let generation = latestDetail.get() + 1
        latestDetail.set(generation)
        let region = visible
        let longEdge = Double(max(canvasPixels.width, canvasPixels.height))
        // Timing log (`MacRenderLog`): what changed since the last sharp render asked for, and when.
        let changed = ContinuousClock.now
        let why = region.size != detailAsked?.region.size ? "zoom" : region != detailAsked?.region ? "pan"
            : s != detailAsked?.settings ? "edit" : "same"
        detailAsked = (region, s)
        let held = dragging
        detailTask = Task { [weak self] in
            if settle > .zero { try? await Task.sleep(for: settle) }
            guard let self, !Task.isCancelled, generation == self.latestDetail.get() else { return }
            // Mid-drag, no scopes: the release's exact preview measures them.
            let analysis = self.analysis, masks = self.masks.masks, scopes = self.showScopes && !self.dragging
            let scopeRegion = self.scopeRegion, zoom = self.scopeZoom, map = self.showsSharpeningMap
            let masksFinding = if case .finding = self.masks { true } else { false }
            // Held still mid-drag with the decode changed (Exposure, white balance, noise), the
            // drag's frames don't measure the analysis for it: measured here, on the RAW queue,
            // rather than waiting for the release's exact picture.
            let measuresOwn = !Self.analysisFits(analysis, s)
            guard self.dragging || !measuresOwn, !(masksFinding && s.needsMasks) else {
                self.detailWaiting = true
                return
            }
            let latest = self.latestDetail
            let asked = ContinuousClock.now
            let timing = OSAllocatedUnfairLock(initialState: [String]())
            let rendered = await Background.editorRAW { () -> PhotoEngine.DetailResult? in
                guard latest.get() == generation else { return nil }
                let started = ContinuousClock.now
                timing.withLock { $0.append("queued \(PhotoEngine.ms(since: asked)) ms") }
                let analysis = measuresOwn ? engine.analysis(for: s) : analysis
                if measuresOwn { timing.withLock { $0.append("analysis \(PhotoEngine.ms(since: started)) ms") } }
                let result = engine.renderDetail(settings: s, region: region, longEdge: longEdge, analysis: analysis, masks: masks,
                                    scopeRegion: scopeRegion, scopeZoom: zoom, scopes: scopes, sharpeningMap: map,
                                    isCurrent: { latest.get() == generation },
                                    note: { line in timing.withLock { $0.append(line) } })
                timing.withLock { $0.append("render \(PhotoEngine.ms(since: started)) ms") }
                return result
            }
            let notes = timing.withLock { $0.joined(separator: ", ") }
            guard !Task.isCancelled, generation == latest.get(), self.engine === engine, let rendered else {
                MacRenderLog.write("sharp \(why)\(held ? " (held)" : ""): dropped, newer asked; \(notes)")
                return
            }
            self.picture.detail = (rendered.image, rendered.rect)
            MacRenderLog.write("""
                sharp \(why)\(held ? " (held)" : ""): shown \(PhotoEngine.ms(since: changed)) ms \
                after the change (settle \(PhotoEngine.ms(settle)) ms); \(notes)
                """)
            // Then, once view and edit stay put (`widenSettle`), the whole frame held at this zoom
            // so later pans are finish-only; its own task, so this one ends with the area shown.
            // Only an edit stops it, never a pan or zoom: pans are what it's for (Dec 14: stopped
            // by pans, each pan read the file again for 10 s).
            let widening = rendered.widening
            let stillWanted = self.isStillWanted(engine: engine, settings: s)
            Task { [weak self] in
                try? await Task.sleep(for: Self.widenSettle)
                guard stillWanted(), self?.isZoomedIn == true else { return }
                let took = await Self.timed(on: Background.editorRAW) { widening.run(isCurrent: stillWanted) }
                MacRenderLog.write("whole frame held: \(took)\(stillWanted() ? "" : " (the edit changed: stopped)")")
            }
            // Scopes from the full-resolution pixels while the view and area stay put; none if
            // the area isn't within the zoomed view (the preview's measure stands).
            if region == self.visible, scopeRegion == self.scopeRegion, zoom == self.scopeZoom, scopes,
               rendered.histogram != nil {
                self.scopes.set(vector: rendered.vectorTrace, waveform: rendered.waveformTrace, histogram: rendered.histogram)
                self.sharpScopes = (scopeRegion ?? region, s, zoom)
            }
        }
    }

    /// Not zoomed in, once the exact picture is shown and the editor has been still a moment
    /// (`widenSettle`): the whole frame held at full size (`PhotoEngine.prepareFullSize`), so a
    /// click to 100 % is finish-only. Skipped if anything changes first (`latestDetail`).
    private func prepareFullSize() {
        guard !isZoomedIn, let engine, Self.analysisFits(analysis, settings), !(masks.isFinding && settings.needsMasks)
        else { return }
        let s = settings, analysis = self.analysis, masks = self.masks.masks
        // Only an edit (or another photo) stops it: zooming in is what it's for.
        let wanted = WantedEdit(engine: ObjectIdentifier(engine), settings: s)
        wantedEdit.withLock { $0 = wanted }
        let stillWanted = isStillWanted(engine: engine, settings: s)
        // The zoomed preview too, held beside the fitted one (`PhotoEngine.preparePreview`):
        // zooming in then neither decodes nor makes masks.
        let fitted = previewLongEdge, zoomedEdge = zoomedPreviewEdge
        engine.keptPreviewEdges = [fitted, zoomedEdge]
        Task {
            try? await Task.sleep(for: Self.widenSettle)
            guard stillWanted() else { return }
            if zoomedEdge != fitted {
                let took = await Self.timed(on: Background.prime) {
                    engine.preparePreview(longEdge: zoomedEdge, settings: s, masks: masks, isCurrent: stillWanted)
                }
                MacRenderLog.write("zoomed preview \(Int(zoomedEdge)) px prepared: \(took)")
                guard stillWanted() else { return }
            }
            let took = await Self.timed(on: Background.editorRAW) {
                engine.prepareFullSize(settings: s, analysis: analysis, masks: masks, isCurrent: stillWanted)
            }
            MacRenderLog.write("full size prepared: \(took)\(stillWanted() ? "" : " (the edit changed: stopped)")")
        }
    }

    /// `work` on a background queue (`Background.editorRAW`, `.prime`), for the render log:
    /// "queued N ms, took N ms".
    private static func timed(on queue: (@escaping @Sendable () -> String) async -> String,
                              _ work: @escaping @Sendable () -> Void) async -> String {
        let asked = ContinuousClock.now
        return await queue {
            let started = ContinuousClock.now
            work()
            return "queued \(PhotoEngine.ms(since: asked)) ms, took \(PhotoEngine.ms(since: started)) ms"
        }
    }

    /// The photo (its engine) and edit the sharp area is wanted for now, readable from the RAW
    /// queue: the whole frame held (`Widening`, `prepareFullSize`) stops only if these change.
    private struct WantedEdit: Equatable {
        let engine: ObjectIdentifier?
        let settings: EditSettings
    }
    private let wantedEdit = OSAllocatedUnfairLock<WantedEdit?>(initialState: nil)

    /// Whether `settings` on `engine` is still the edit wanted (`wantedEdit`): any thread.
    private func isStillWanted(engine: PhotoEngine, settings: EditSettings) -> @Sendable () -> Bool {
        let wanted = WantedEdit(engine: ObjectIdentifier(engine), settings: settings), box = wantedEdit
        return { box.withLock { $0 } == wanted }
    }

    /// Zoomed in far enough that a sharp render of the visible area is drawn over the preview.
    private var isZoomedIn: Bool { visible.width < 0.9 || visible.height < 0.9 }

    // MARK: Before, for the split

    /// What Before was rendered for: the same picture until one of these changes, so moving a
    /// slider on the edit doesn't render it again. `region` only for its sharp zoomed area.
    private struct BeforeKey: Equatable {
        let settings: EditSettings
        let longEdge: Double
        var region: CGRect?
    }
    /// What Before (the preview) was last asked for: set when asked, so one that fails isn't
    /// asked again until the crop or size changes.
    private var beforeFor: BeforeKey?
    private var beforeTask: Task<Void, Never>?

    /// Renders Before for the split once it's out of date (a new photo, page, crop, preview size
    /// or masks, or an edit outside the page), after the edit's render (the same queue), so the
    /// edit's picture never waits for it. Not while a control drags: the drag's end asks again.
    private func scheduleBefore() {
        guard comparing, phase == .ready, let engine else { return }
        let key = BeforeKey(settings: beforeSettings, longEdge: previewLongEdge)
        guard key != beforeFor else { return }
        // Another crop or size: the old Before wouldn't line up with the edit, so the split
        // waits for the new one (after a drag, on its release). Any other change (the page's
        // Before starting mid-drag) leaves the old one up until then.
        if beforeFor.map({ $0.longEdge != key.longEdge || $0.settings.differs(in: .geometry, from: key.settings) }) ?? true {
            picture.before = nil
        }
        guard !dragging else { return }
        beforeFor = key
        beforeTask?.cancel()
        let generation = self.generation
        // The page's Before keeps the rest of the edit, masks and Portrait too.
        let masks = self.masks.masks
        beforeTask = Task { [weak self] in
            let image = await Background.editor {
                engine.previewLongEdge = key.longEdge
                return engine.render(PhotoEngine.RenderRequest(settings: key.settings, masks: masks, scopes: false))?.image
            }
            guard let self, !Task.isCancelled, generation == self.generation, self.beforeFor == key, let image else { return }
            self.picture.before = image
        }
    }

    /// The split is off (or the photo is closing): Before and its sharp area go.
    private func dropBefore() {
        beforeTask?.cancel()
        beforeFor = nil
        dropBeforeDetail()
        picture.clearBefore()
    }

    private var beforeDetailTask: Task<Void, Never>?
    /// What Before's sharp area shown was rendered for, and what the one under way is for.
    private var beforeDetailFor: BeforeKey?
    private var beforeDetailAsked: BeforeKey?
    private let latestBeforeDetail = LatestGeneration()

    /// Once zoom and pan have been still a moment, renders Before's part of the visible area
    /// from the full RAW, as `scheduleDetail` does the edit's.
    private func scheduleBeforeDetail(settle: Duration = holdSettle) {
        guard comparing, isZoomedIn, !dragging, let engine else {
            if !(comparing && isZoomedIn) { dropBeforeDetail() }
            return
        }
        let key = BeforeKey(settings: beforeSettings, longEdge: Double(max(canvasPixels.width, canvasPixels.height)),
                            region: visible)
        // Shown, or on its way: a change to the edit doesn't start it again.
        guard key != beforeDetailFor, key != beforeDetailAsked else { return }
        beforeDetailAsked = key
        beforeDetailTask?.cancel()
        let generation = latestBeforeDetail.get() + 1
        latestBeforeDetail.set(generation)
        let latest = latestBeforeDetail
        let masks = self.masks.masks
        beforeDetailTask = Task { [weak self] in
            if settle > .zero { try? await Task.sleep(for: settle) }
            guard let self, !Task.isCancelled, generation == latest.get() else { return }
            // A drag began while it settled: asked again when the drag ends.
            guard !self.dragging else { self.beforeDetailAsked = nil; return }
            let rendered = await Background.editorRAW {
                engine.renderDetail(settings: key.settings, region: key.region ?? PhotoEngine.wholePicture,
                                    longEdge: key.longEdge, analysis: engine.analysis(for: key.settings), masks: masks,
                                    scopes: false, isCurrent: { latest.get() == generation })
            }
            guard !Task.isCancelled, generation == latest.get(), self.engine === engine, let rendered else { return }
            self.picture.beforeDetail = (rendered.image, rendered.rect)
            self.beforeDetailFor = key
        }
    }

    /// Before's sharp area stays through any change that leaves Before as it is (the page's own).
    private func dropStaleBeforeDetail() {
        if let shown = beforeDetailFor, shown.settings != beforeSettings { dropBeforeDetail() }
    }

    /// Before's sharp area is stale: gone at once, along with any render of it under way.
    private func dropBeforeDetail() {
        latestBeforeDetail.set(latestBeforeDetail.get() + 1)
        beforeDetailTask?.cancel()
        beforeDetailFor = nil
        beforeDetailAsked = nil
        picture.clearBeforeDetail()
    }

    nonisolated private static func analysisFits(_ analysis: EditAnalysis?, _ s: EditSettings) -> Bool {
        analysis?.matches(s) ?? !EditAnalysis.isNeeded(for: s)
    }

    // MARK: Loading ahead

    /// The photos to load ahead of the one open (the next first), set by the editor screen.
    var neighbours: () -> [String] = { [] }
    private var preloading: Task<Void, Never>?
    private var preloadedFor: VariantRef?

    /// Regenerate Masks (docs/MASKS-PLAN.md M3, R6): the photo's auto masks measured again and
    /// saved for every variant; `groups` only (a part's, People's: the person, skin and faces), or
    /// all. Every mask on those groups moves, in every variant (`MaskRegion.maskGroup`). Undo goes
    /// back to the masks before.
    var canRegenerateMasks: Bool {
        guard photo != nil, !readOnly, source != nil, !regeneratingMasks else { return false }
        if case .finding = masks { return false }
        return true
    }

    @Published private(set) var regeneratingMasks = false

    func regenerateMasks(_ groups: Set<String>? = nil) {
        guard canRegenerateMasks, let photo, let library = session.library, let source else { return }
        let key = photo.key
        regeneratingMasks = true
        let previous = masks, previousTask = masksTask
        masks = .finding
        let generation = self.generation
        Task { () -> EditMasks? in
            defer { regeneratingMasks = false }
            do {
                let (result, before) = try await library.regenerateMasks(of: key, groups: groups, source: source,
                                                                         editing: photo.id)
                guard generation == self.generation else { return nil }
                masksTask = Task { result }
                masks = .found(result)
                // The edits to go back to keep the masks they were made on; this one moves on,
                // as an undo step.
                pinMasks(before)
                let moved = settings.unpinningMasks(Set(before.keys))
                loadedMaskVersions = moved.maskVersions
                loadedRemovals = nil
                inHand = (moved.maskVersions, nil)
                settings = moved
                // With removals: theirs, measured again from the regenerated photo's (unless
                // setting `moved` asked for them already).
                if settings.removalMasksKey != loadedRemovals { reloadMasks() }
                pictureChanged()
                return result
            } catch {
                guard generation == self.generation else { return nil }
                // The masks in use stay.
                masks = previous
                masksTask = previousTask
                say("Couldn't regenerate the masks: \(error.localizedDescription)", error: true)
                return nil
            }
        }
    }

    /// Once the photo open has rendered: the photos either side are made ready, giving way to the
    /// editor's renders. Their originals download together; then each is decoded and rendered,
    /// and its masks, faces and Auto's scene measured, one at a time, the next photo first.
    private func preloadNeighbours() {
        guard let photo, preloadedFor != photo, let library = session.library else { return }
        preloadedFor = photo
        preloading?.cancel()
        let keys = neighbours(), engines = self.engines, edge = fittedLongEdge, session = self.session
        preloading = Task {
            let downloads = keys.map { key in
                Task { () -> (String, Variant, URL)? in
                    guard let variant = await library.mainVariant(of: key), !variant.deleted,
                          let raw = try? await session.originalFile(for: key, asked: false, holding: true) else { return nil }
                    return (key, variant, raw)
                }
            }
            for download in downloads {
                guard !Task.isCancelled, let (key, variant, raw) = await download.value else { continue }
                guard let (engine, start) = await Background.prime({ () -> (PhotoEngine, EditSettings)? in
                    guard let (engine, start, _) = try? Self.engine(for: variant, raw: raw, in: engines, previewLongEdge: edge)
                    else { return nil }
                    return (engine, start)
                }) else { continue }
                // Saved masks instead of measuring them.
                await library.useSavedMasks(of: key, in: engine.reading, versions: start.maskVersions,
                                            saving: !variant.isReadOnly)
                await Background.prime {
                    engine.preload(settings: start, prime: [.analysis, .faces, .people, .subject, .scene, .masks, .autoScene])
                }
                engines.trim()
            }
        }
    }

    // MARK: Autosave

    private var unsaved = false
    private var autosaveTask: Task<Void, Never>?

    private func scheduleAutosave() {
        // The Refinery's draft is never written: its stock isn't saved (`refining`).
        guard !readOnly, replacing != .unsaved, phase == .ready, conflict == nil, refining == nil else { return }
        unsaved = true
        autosaveTask?.cancel()
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await self?.writeVariant()
        }
    }

    private func writeVariant() async {
        // Mid-drag (a slider, a handle, a brush stroke): saved when it ends (`setDragging`).
        guard unsaved, !dragging, conflict == nil, refining == nil, let photo, let library = session.library else { return }
        unsaved = false
        if await !write(currentEdit, to: photo, in: library) { unsaved = true }
    }

    /// Writes an edit to its variant (autosave, and leaving the photo). False if it couldn't.
    /// `flush` false: written here and sent to the store later (`flushOutbox`).
    private func write(_ edit: EditSnapshot, to photo: VariantRef, in library: LightsmithLibrary, flush: Bool = true) async -> Bool {
        // Its brushes' files first.
        await drawnSaving?.value
        do {
            try await library.updateVariant(photo.id, of: photo.key, settings: edit.settings, auto: .some(edit.auto), flush: flush)
            return true
        } catch {
            say("Couldn't save the edit: \(error.localizedDescription)", error: true)
            return false
        }
    }

    /// ⌘D: saves this variant, then carries on editing a copy of it. With the Refinery open, the
    /// draft comes off first (its stock isn't saved, so neither variant may point at it), the copy
    /// is made from the edit as it was, and the draft goes on the copy, as on the next photo.
    func duplicateAsVariant() {
        guard !readOnly, conflict == nil, phase == .ready, !savingRefinery, let photo, let library = session.library
        else { return }
        autosaveTask?.cancel()
        takeDraftOff()
        Task {
            await writeVariant()
            do {
                let copy = try await library.duplicateVariant(photo.id, of: photo.key)
                saveHistory()
                let ref = VariantRef(key: photo.key, id: copy.id)
                self.photo = ref
                variantName = copy.name
                histories[ref] = history
                if refinery?.colourFrom == photo { refinery?.colourFrom = ref }
                session.changed()
                say("Now editing “\(copy.name)”")
            } catch {
                say("Couldn't duplicate: \(error.localizedDescription)", error: true)
            }
            applyDraft()
        }
    }

    // MARK: Other devices

    private var remoteWatch: AnyCancellable?

    private func watchOtherDevices(key: String) {
        remoteWatch = session.$remoteChanges
            .dropFirst()
            .filter { $0.keys.contains(key) }
            .sink { [weak self] changes in
                MainActor.assumeIsolated { self?.otherDevicesChanged(changes, key: key) }
            }
    }

    private func otherDevicesChanged(_ changes: LibrarySession.RemoteChanges, key: String) {
        guard !readOnly, conflict == nil, let ref = photo, ref.key == key else { return }
        Task {
            guard let library = session.library else { return }
            let variant = await library.variant(ref.id, of: key)
            guard photo == ref, conflict == nil else { return }
            if variant == nil || variant?.deleted == true {
                if await library.item(key) != nil { conflict = .deleted }
            } else if let variant, changes.variants.contains(ref),
                      variant.modified.device.id != library.device.id, variant.settings != settings {
                conflict = .changed(device: variant.modified.device.name, theirs: variant.settings, theirsAuto: variant.auto)
            }
            if conflict != nil { autosaveTask?.cancel() }
        }
    }

    func loadTheirs() {
        guard case .changed(_, let theirs, let theirsAuto) = conflict else { return }
        // A tool on keeps their edit: its Cancel mustn't put back this one's part.
        finishTool(keep: true)
        conflict = nil
        unsaved = false
        openEdit(EditSnapshot(settings: theirs, auto: theirsAuto))
    }

    func keepMine() {
        guard case .changed = conflict else { return }
        conflict = nil
        unsaved = true
        Task { await writeVariant() }
    }

    func keepAsNewVariant() {
        guard conflict == .deleted, let photo, let library = session.library else { return }
        conflict = nil
        Task {
            do {
                let name = await library.defaultVariantName(for: settings, of: photo.key)
                let variant = try await library.createVariant(of: photo.key, name: name, settings: settings, auto: autoBaseline)
                self.photo = VariantRef(key: photo.key, id: variant.id)
                variantName = variant.name
                unsaved = false
                session.changed()
            } catch {
                say("Couldn't keep it: \(error.localizedDescription)", error: true)
            }
        }
    }
}

/// The picture and its sharp zoomed-in area, watched only by the canvas (they change with
/// every render).
@MainActor
final class MacEditorPicture: ObservableObject {
    @Published private(set) var preview: CGImage?
    /// The overlay over the picture and its sharp area (a mask's tint, a removal's area, a
    /// stroke being painted): apart from the picture (`PhotoEngine.renderOverlay`).
    @Published private(set) var overlay: CGImage?
    /// The visible area at full resolution, over the preview (normalized rect).
    @Published var detail: (image: CGImage, rect: CGRect)?

    /// Before, for the split (`MacEditorModel.comparing`), the size of the preview.
    @Published var before: CGImage?
    /// Before's part of the visible area at full resolution, over `before` (normalized rect).
    @Published var beforeDetail: (image: CGImage, rect: CGRect)?

    func show(_ image: CGImage) {
        if preview !== image { preview = image }
    }
    func showOverlay(_ image: CGImage?) {
        if overlay !== image { overlay = image }
    }
    func clearDetail() { if detail != nil { detail = nil } }
    func clearBefore() { if before != nil { before = nil }; clearBeforeDetail() }
    func clearBeforeDetail() { if beforeDetail != nil { beforeDetail = nil } }
    func clear() { preview = nil; overlay = nil; clearDetail(); clearBefore() }
}


/// The pixel under the pointer, on the vectorscope: watched only by its marker, as it changes
/// with every move of the mouse. Read from what's on screen (the sharp zoomed area where it
/// covers the point), again whenever the picture changes under a still pointer; none while a
/// mask's tint is over the picture.
@MainActor
final class PixelProbe: ObservableObject {
    @Published private(set) var current: Vectorscope.Probe?
    /// The pointer's place over the picture (normalized; nil: elsewhere).
    @Published var point: CGPoint?
    /// The area the scopes measure (`MacEditorModel.scopeTarget`), for the waveform's column.
    var area = PhotoEngine.wholePicture
    private var watch: AnyCancellable?

    init(picture: MacEditorPicture) {
        watch = Publishers.CombineLatest3(picture.$preview, picture.$detail, $point)
            .sink { [weak self] preview, detail, point in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let probe = Self.probe(preview: preview, detail: detail, at: point, area: self.area)
                    if self.current != probe { self.current = probe }
                }
            }
    }

    private static func probe(preview: CGImage?, detail: (image: CGImage, rect: CGRect)?, at point: CGPoint?,
                              area: CGRect) -> Vectorscope.Probe? {
        guard let point, let preview else { return nil }
        let sharp = detail.flatMap { d in
            d.rect.contains(point) ? Scopes.pixel(of: d.image, at: point.relative(to: d.rect)) : nil
        }
        guard let c = sharp ?? Scopes.pixel(of: preview, at: point) else { return nil }
        let inArea = point.relative(to: area)
        return Vectorscope.Probe(position: Scopes.vectorPosition(c.r, c.g, c.b),
                                 color: Color(.sRGB, red: c.r, green: c.g, blue: c.b),
                                 luma: 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b,
                                 column: (0...1).contains(inArea.x) && (0...1).contains(inArea.y) ? inArea.x : nil)
    }
}

extension CGPoint {
    /// Where this point sits within `rect`, 0…1 across each side (top-left origin, unclamped).
    func relative(to rect: CGRect) -> CGPoint {
        CGPoint(x: (x - rect.minX) / rect.width, y: (y - rect.minY) / rect.height)
    }
}

extension MacEditorModel: MaskPartEditing {}

extension MacEditorModel: EditHistoryHosting {}

extension MacEditorModel: PasteEditor {}

/// The RAW shown in the editor, readable from any queue.
private final class ShownRAW: @unchecked Sendable {
    private let lock = NSLock()
    private var url: URL?
    func set(_ url: URL?) { lock.withLock { self.url = url } }
    func get() -> URL? { lock.withLock { url } }
}

/// The Mac editor's render timings (preview renders, slider frames, the sharp zoomed area, the
/// whole frame held), in ~/Library/Logs/Lightsmith/render.log: the unified log needs admin
/// rights to read. Past 2 MB it becomes render.old.log and starts again (`RollingLogFile`). On its
/// own queue, never the render's or the main thread.
enum MacRenderLog {
    private static let file = RollingLogFile(
        folder: FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/Lightsmith"),
        name: "render", maxBytes: 2_000_000)

    static func write(_ line: String) {
        let stamped = RollingLogFile.stamp() + " " + line
        queue.async { file.append(stamped) }
    }

    /// The log (the older part first, if it has rolled over) saved where the owner picks: it
    /// lives in the app's container, which macOS lets no other app read, even with sudo.
    @MainActor static func save() {
        let text = queue.sync { file.contents() }
        let panel = NSSavePanel()
        let name = DateFormatter()
        name.dateFormat = "yyyy-MM-dd HH.mm"
        panel.nameFieldStringValue = "Lightsmith render log \(name.string(from: Date())).log"
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let out = panel.url else { return }
        do {
            try text.write(to: out)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private static let queue = DispatchQueue(label: "Lightsmith.MacRenderLog", qos: .utility)
}
