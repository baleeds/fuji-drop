import Combine
import CoreImage
import LightsmithKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import ImageIO
import os

/// One variant open in the editor: the photo's original from the library, the settings being edited, and
/// a live preview with scopes.
///
/// Preview: the RAW is decoded once at screen size (~50 ms on an iPhone 16) and cached; every
/// other change re-runs the rest of the pipeline on that cache (2–4 ms). While exposure or white
/// balance are being dragged, the cache is adjusted approximately; letting go decodes again with
/// the exact values. Exports render with the same code at full size.
///
/// Noise: a RAF starts with noise reduction tuned for its ISO (`NoiseTuning`). Averaging frames
/// happens before saving, in Merge (`FrameMerger`); a merged DNG has no noise sliders.
@MainActor
final class EditorModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        case ready
        case failed(String)
    }

    typealias Tool = EditorTool

    /// The Color tool's pages: white balance, vibrance, saturation and Density; the colour
    /// editor's ranges (docs/STOCK-REFINERY-PLAN.md, milestone 5); the wheels with Offset.
    enum ColorPage: String, CaseIterable, Identifiable {
        case basic = "Basic", ranges = "Ranges", wheels = "Wheels"
        var id: String { rawValue }
    }
    @Published var colorPage = ColorPage.basic {
        didSet {
            guard colorPage != oldValue else { return }
            // As for `tool`: a wheel or slider torn down mid-drag, and the Ranges dropper.
            if dragging { setDragging(nil) }
            rangesPageChanged()
        }
    }
    @Published private(set) var phase = Phase.loading
    @Published var settings = EditSettings() {
        didSet {
            guard settings != oldValue else { return }
            // A removal undone or deleted: no longer selected.
            if let id = selectedRemoval, !settings.removals.contains(where: { $0.id == id }) { selectedRemoval = nil }
            // The mask whose ranges show may be gone (an undo, a delete, a sync): its dropper with it.
            if !dragging { rangesPageChanged() }
            // The tool bar's dots are hidden mid-drag: worked out when it ends.
            if !dragging { updateAdjustedTools() }
            if settings.maskVersions != loadedMaskVersions || settings.removalMasksKey != loadedRemovals { reloadMasks() }
            if settings.noise != oldValue.noise { fills.noiseChanged() }
            // Lens Blur needs the Subject (`EditSettings.usesMeasuredMasks`), from any tool.
            if settings.usesLensBlur, !oldValue.usesLensBlur { findMasks() }
            loadDrawn()
            pictureChanged()
            scheduleAutosave()
            fillStale()
            if !dragging { refreshColourProbe() }
        }
    }
    /// Brush and selection files being asked of the library (`loadDrawn`): not asked again
    /// meanwhile.
    private var drawnFilesAsked: Set<String> = []

    /// Puts the edit's brushes' and smart selections' pixels that aren't here (made on the Mac;
    /// docs/MASKS-PLAN.md M5 steps 3, 4) in `DrawnMasks`, however the edit came (opened, undone,
    /// another device's), and renders again.
    private func loadDrawn() {
        let missing = settings.drawnFilesMissing.filter { !drawnFilesAsked.contains($0) }
        let key = target.key
        guard !missing.isEmpty, let library = AppLibrary.shared.library else { return }
        drawnFilesAsked.formUnion(missing)
        let settings = self.settings
        Task {
            await library.loadDrawn(settings, of: key)
            // Asked again at the next change (the library fetches again only now and then).
            drawnFilesAsked.subtract(missing)
            if !Set(missing).isSubset(of: settings.drawnFilesMissing) {
                // The picture changed: the zoomed area and thumbnails too.
                pictureChanged()
                // A removal's area that came: it may be waiting to be filled again.
                fillStale()
            }
        }
    }
    /// The tools whose values differ from a new edit's (their dots in the tool bar; Crop's and
    /// Remove's on Tools).
    @Published private(set) var adjustedTools: Set<Tool> = []

    private func updateAdjustedTools() {
        let adjusted = Set(Tool.allCases.filter { $0.isAdjusted(settings, fresh: fresh) })
        if adjusted != adjustedTools { adjustedTools = adjusted }
    }
    /// The tab shown: one of `Tool.panels` (Crop and Remove are `frameTool`s).
    @Published var tool = Tool.opening {
        didSet {
            guard tool != oldValue else { return }
            if tool == .masks || tool == .portrait { findMasks() }
            if tool == .portrait { measureSplitIfMissing() }
            if tool == .stock { scheduleThumbnails(); Task { await refreshRefinedStocks() } }
            Haptics.selection()
            // A slider torn down mid-drag may never report the drag's end.
            if dragging { setDragging(nil) }
            // The white-balance dropper belongs to Light: armed elsewhere, a tap to look closer
            // would set white balance. The colour dropper goes with its Ranges page.
            pickingNeutral = false
            if tool != .masks { selectionOpen = false; showMask = false }
            if tool != .detail { showBlurMap = false }
            if tool != .portrait { showPortrait = false }
            if tool != .detail, tool != .masks { showSharpening = false }
            pictureChanged()
            // Back on Ranges after editing elsewhere: the colours as they are now.
            rangesPageChanged()
        }
    }

    // MARK: Tool modes

    /// Crop or Remove while it's on (docs/PORTRAIT-PLAN.md › Crop and Remove as tool modes): draw
    /// mode, the picture with the screen to itself and the tool's controls in the glass bar, with
    /// Cancel (Crop) or Undo (Remove) and Done. The tab under it stays as it was left. Nil when
    /// none is.
    @Published private(set) var frameTool: Tool? {
        didSet {
            guard frameTool != oldValue else { return }
            // A slider torn down mid-drag may never report the drag's end.
            if dragging { setDragging(nil) }
            if oldValue == .remove {
                selectedRemoval = nil
                endRemoving()
                // Masks with the removals waited for Remove to end, however it ended.
                measureRemovalMasksIfDue()
            }
            if frameTool == .remove { removalsMade = []; beginRemoving() }
            // No Ranges page shows under a tool mode.
            rangesPageChanged()
            pictureChanged()
        }
    }
    /// The edit when the tool started: what Cancel puts back of the tool's part.
    private var frameToolStart: EditSettings?
    /// Crop is on: the picture shows whole, with the crop frame over it.
    var cropping: Bool { frameTool == .crop }

    /// The tool the Reset buttons reset: the tool mode's while one's on, else the tab's.
    private var panelTool: Tool { frameTool ?? tool }

    /// Crop or Remove started (the Tools sheet). Not while a mask's part is drawn; Remove not on a
    /// photo that can't be edited.
    func startTool(_ t: Tool) {
        guard t.changesFrame, phase == .ready, frameTool == nil, drawing == nil, t != .remove || !readOnly else { return }
        Haptics.selection()
        pickingNeutral = false
        showingOriginal = false
        frameToolStart = settings
        frameTool = t
    }

    /// Done (`keep`) or Cancel: Cancel puts the tool's part of the edit back as it was when it
    /// started. Nothing if no tool's on.
    func finishTool(keep: Bool) {
        guard let t = frameTool else { return }
        Haptics.selection()
        let start = frameToolStart
        // The tool off first, then the edit put back: one render for both.
        frameToolStart = nil
        frameTool = nil
        guard !keep, let start else { return }
        // A fill still under way would land after: dropped.
        if t == .remove, filling != nil { fills.reset() }
        var s = settings
        s.copy(t.part, from: start)
        if s != settings { settings = s }
        if t == .crop { syncAspect() }
    }

    /// The Masks tool's people and scene masks, found the first time the tool is used.
    enum MasksState {
        case unknown, finding
        case found(EditMasks)
        case failed(String)

        var masks: EditMasks? { if case .found(let m) = self { return m } else { return nil } }
        var isFinding: Bool { switch self { case .unknown, .finding: return true; default: return false } }
    }

    @Published private(set) var masks = MasksState.unknown {
        // Masked adjustments change the picture the colour editor gets: read again.
        didSet {
            colourProbeTask?.cancel(); colourProbe = nil; colourProbePending = nil; refreshColourProbe()
            if masks.masks != nil { measureSplitIfMissing() }
        }
    }
    /// The Masks tool's selected item (a layer's id; docs/MASKS-PLAN.md M3); nil: the first.
    @Published var selectedMask: UUID? {
        didSet {
            guard selectedMask != oldValue else { return }
            if overlay != nil { overlayChanged() }
            matteIfPicked()
            // The ranges are the mask's: another mask's aren't picked or shown.
            rangesPageChanged()
        }
    }
    /// The item the Masks tool is adjusting: the selected one, else the first. Not Portrait's
    /// person and skin (`listedMaskItems`).
    var selectedItem: MaskItem? { settings.listedMaskItem(selected: selectedMask) }

    /// A mask's sections (docs/PORTRAIT-PLAN.md, one slider set for every mask): its sliders'
    /// (`MaskRegion.sliderSections`), then Color Tools, one shown at a time.
    static let colorToolsSection = "Color Tools"
    /// Portrait's and a mask's sections as tabs, one shown at a time; off, every section under its
    /// header, as on the Mac. A trial (Dec 17, the ⋯ menu), to compare the two on the phone.
    @Published var sectionTabs = UserDefaults.standard.object(forKey: "editor.sectionTabs") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(sectionTabs, forKey: "editor.sectionTabs")
            if sectionTabs != oldValue { maskPageChanged() }
        }
    }
    /// The mask section shown, by title; one the selected mask hasn't: its first.
    @Published var maskSection = "Light" {
        didSet { if maskSection != oldValue { maskPageChanged() } }
    }
    /// Color Tools' page: the mask's colour editor's ranges, or its wheels.
    @Published var maskColorPage = MaskColorPage.ranges {
        didSet { if maskColorPage != oldValue { maskPageChanged() } }
    }
    /// Another section or page of the mask: a slider torn down mid-drag, and its ranges' dropper.
    private func maskPageChanged() {
        if dragging { setDragging(nil) }
        rangesPageChanged()
    }
    /// The sections a mask's region shows: its sliders', then Color Tools when it has them.
    static func maskSections(of region: MaskRegion) -> [String] {
        region.sliderSections.map(\.title) + (region.hasColorTools ? [colorToolsSection] : [])
    }
    /// The section shown of `sections` (`maskSections`): `maskSection`, or the first.
    func shownMaskSection(of sections: [String]) -> String {
        sections.contains(maskSection) ? maskSection : sections.first ?? maskSection
    }

    // MARK: Portrait

    /// Whether the photo has people or faces (`PhotoReading.hasPeople`), before the Masks or
    /// Portrait tab finds its masks: checked as the photo opens.
    @Published private(set) var photoHasPeople = false
    /// The Portrait tab shows (docs/PORTRAIT-PLAN.md): the photo has people or faces, or the edit
    /// uses Portrait.
    var showsPortrait: Bool { settings.showsPortrait(photoHasPeople: photoHasPeople, found: masks.masks) }
    /// Portrait's Person and Skin can be adjusted; its Face, Eyes, Mouth and Hair.
    var portraitHasPeople: Bool { settings.portraitHasPeople(found: masks.masks) }
    var portraitHasFaces: Bool { settings.portraitHasFaces(found: masks.masks) }
    /// Portrait's eye: what it found shown over the picture (`MaskOverlay.portrait`).
    @Published var showPortrait = false {
        didSet { if showPortrait != oldValue { overlayChanged() } }
    }
    /// The faces found, for Portrait's count; nil until the masks are.
    var portraitFaceCount: Int? { masks.masks.map { $0.faces?.faces.count ?? 0 } }

    // MARK: Portrait's people (docs/PER-PERSON-PLAN.md)

    /// Portrait's selected person: a face's index in the masks' faces (largest first); nil: All.
    /// Kept while switching sections and tools (this model is one photo's).
    @Published var portraitPerson: Int? {
        didSet { if portraitPerson != oldValue, overlay != nil { overlayChanged() } }
    }
    /// The faces in Portrait's strip: those shown, largest first, with their people.
    var portraitFaces: [PortraitFace] {
        guard let source else { return [] }
        return settings.portraitFaces(found: masks.masks, source: source.size)
    }
    /// The selected person's face, while it shows.
    var portraitSelected: PortraitFace? {
        guard let i = portraitPerson else { return nil }
        return portraitFaces.first { $0.index == i }
    }
    /// Where the picture zooms for Portrait: the selected person's face, while Portrait shows;
    /// nil otherwise (back to fit).
    var portraitZoom: CGRect? {
        guard tool == .portrait, frameTool == nil else { return nil }
        return portraitSelected?.square
    }
    /// The finished picture's size, pixels: the face zoom's 100 %.
    var finishedPixels: CGSize { source.map { settings.finishedSize(of: $0.size) } ?? .zero }
    /// Whether a person's sliders can move: their share of the people is measured.
    var portraitSplitReady: Bool { masks.masks?.split != nil }

    private var measuringSplit = false

    /// Masks saved before people were split (`MeasurementKey` 3) split now, for Portrait's people:
    /// not saved, measured again the next time the photo opens.
    private func measureSplitIfMissing() {
        guard !measuringSplit, tool == .portrait || !settings.portraitPeople.isEmpty, let found = masks.masks, found.lacksSplit,
              let reading else { return }
        measuringSplit = true
        Task {
            let measured = await Background.editor { reading.measuringSplit(found) }
            measuringSplit = false
            guard var current = masks.masks, current.split == nil, let split = measured.split else { return }
            current.split = split
            masks = .found(current)
            if !settings.portraitPeople.isEmpty { pictureChanged() }
        }
    }

    /// Portrait's section shown (one at a time on the phone).
    @Published var portraitSection = PortraitSection.person {
        didSet { if portraitSection != oldValue, dragging { setDragging(nil) } }
    }
    /// The selected mask's part whose controls show in the open Selection strip (docs/MASKS-PLAN.md
    /// M5); nil or one it doesn't have: its first.
    @Published var selectedSelection: UUID? {
        didSet { if selectedSelection != oldValue { matteIfPicked() } }
    }
    /// Tints what the selected mask will change (`MaskOverlay`), dimming the rest: the Selection
    /// strip's eye.
    @Published var showMask = false {
        didSet {
            guard showMask != oldValue else { return }
            overlayChanged()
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
    /// The picture as what all sharpening adds (`SharpeningMap`): the eye beside RAW Sharpening,
    /// Sharpening and a mask's Sharpening. Off when leaving Detail and Masks.
    @Published var showSharpening = false {
        didSet {
            guard showSharpening != oldValue else { return }
            pictureChanged()
        }
    }
    /// The picture shown is the sharpening map: the edit's, not Before's or while cropping; on a
    /// RAF on LibRaw only, where it's developed from the held light rather than decoded twice.
    private var showsSharpeningMap: Bool {
        showSharpening && !showingOriginal && frameTool == nil && source.map { LibRawBacking.uses($0.url) } == true
    }
    /// The Selection strip under the mask chips is open (docs/MASKS-PLAN.md, Masks panel): the
    /// selected mask's parts and their edges show, and the mask with them.
    @Published var selectionOpen = false {
        didSet {
            guard selectionOpen != oldValue else { return }
            showMask = selectionOpen
            matteIfPicked()
        }
    }
    /// A mask chip tapped: selects it.
    func selectMask(_ item: MaskItem) {
        if item.id != selectedItem?.id { Haptics.selection() }
        selectedMask = item.id
    }

    /// The Masks tool's +: a new layer on the region's mask (People: the one there is), selected:
    /// a found one with the Selection strip closed (adjusting is next), a drawn one in draw mode
    /// (making it is).
    func addMask(_ region: MaskRegion) {
        Haptics.selection()
        adding(region) {
            let id = settings.addMaskItem(region)
            selectedMask = id
            if !region.isDrawn { selectionOpen = false }
            return selectedItem.map { ($0.id, $0.main.selections[0].id) }
        }
    }

    // MARK: Draw mode

    /// What draw mode draws on the phone (docs/MASKS-PLAN.md, The phone): the + and Add menus'
    /// Draw, and the strip's Draw.
    static let drawnRegions: [MaskRegion] = [.linearGradient, .radialGradient, .brush]

    /// Whether this iPhone selects objects (Vision's iterative segmentation, iOS 27): the + and
    /// Add menus' Select Object, and the strip's Select Again.
    static var canSelectObjects: Bool {
        if #available(iOS 27, *) { return true }
        return false
    }

    /// Drawing a mask's part over the picture (docs/MASKS-PLAN.md, The phone): the editor's
    /// panel, tool row and top bar hide, the mask shows, and the draw bar holds the part's
    /// controls. One finger draws (a gradient's handles); two zoom and pan.
    struct Drawing {
        let layer: UUID
        let selection: UUID
        /// The edit before drawing began (before the part was added, when it's new): Cancel goes
        /// back to it.
        let start: EditSettings
        /// This drawing, among others of the same part (what Vision selects for one given up is
        /// dropped).
        let id = UUID()
    }
    @Published private(set) var drawing: Drawing?

    /// The part being drawn, if it's still there.
    var drawnSelection: MaskSelection? {
        guard let d = drawing, let layer = settings.layers.first(where: { $0.id == d.layer }) else { return nil }
        return layer.selections.first { $0.id == d.selection }
    }

    /// The gradient being drawn, its handles over the picture.
    var drawnGradient: MaskGradient? { drawnSelection?.gradient }
    /// Whether a brush is painted over the picture: the part being drawn's, or Remove's.
    var drawsBrush: Bool { brushTarget != nil }
    /// The object being selected over the picture: the part drawn, when it's one, or what Remove
    /// marks as an object.
    var drawnObject: MaskSelected? { selectTarget?.selected }

    /// Draw mode: a mask's part drawn, or a tool mode (Crop, Remove) on.
    var inDrawMode: Bool { drawing != nil || frameTool != nil }

    /// The brush painted over the picture: the part drawn's, or Remove's (not while it fills).
    private var brushTarget: (layer: UUID, selection: UUID, brush: MaskBrush)? {
        if let r = removing { return removeMarking == .brush && filling == nil ? (r.id, r.brushID, r.brush) : nil }
        guard let d = drawing, let brush = drawnSelection?.brush else { return nil }
        return (d.layer, d.selection, brush)
    }

    /// The object selected over the picture, and the drawing it's for (what Vision selects for one
    /// given up is dropped).
    private var selectTarget: (layer: UUID, selection: UUID, selected: MaskSelected, session: UUID)? {
        if let r = removing { return removeMarking == .object && filling == nil ? (r.id, r.id, r.selected, r.id) : nil }
        guard let d = drawing, let object = drawnSelection?.selected else { return nil }
        return (d.layer, d.selection, object, d.id)
    }

    /// A brush's pixels changed: the part drawn's, or Remove's.
    private func setBrush(_ brush: MaskBrush, layer: UUID, selection: UUID) {
        if removing?.id == layer { removing?.brush = brush } else { settings[brush: layer, selection: selection] = brush }
    }

    /// An object's selection changed: the part drawn's, or Remove's.
    private func setSelected(_ selected: MaskSelected, layer: UUID, selection: UUID) {
        if removing?.id == layer { markStep(); removing?.selected = selected } else { settings[selected: layer, selection: selection] = selected }
    }

    /// Adds a mask or part of `region` (`add` returns its layer's and its own id): a drawn one
    /// starts draw mode from the edit as it was before (Cancel goes back to it).
    private func adding(_ region: MaskRegion, _ add: () -> (layer: UUID, selection: UUID)?) {
        let start = settings
        guard let ids = add(), region.isDrawn else { return }
        beginDrawing(layer: ids.layer, selection: ids.selection, from: start)
    }

    /// The strip's Draw: draws the part again over the picture.
    func draw(_ selection: MaskSelection, in item: MaskItem) {
        beginDrawing(layer: item.id, selection: selection.id, from: settings)
    }

    private func beginDrawing(layer: UUID, selection: UUID, from start: EditSettings) {
        selectedMask = layer
        selectedSelection = selection
        drawing = Drawing(layer: layer, selection: selection, start: start)
        selectSubtracts = false
        showMask = true
        if drawnObject != nil { prepareSelectModel() }
    }

    /// Done drawing: back to the editor with the Selection strip open on the part (an object's
    /// edge refined now, `matte`).
    func doneDrawing() {
        guard let d = drawing else { return }
        Haptics.selection()
        endStroke()
        strokes.forget()
        let object = drawnObject != nil
        drawing = nil
        selector = nil
        if object { matte(d.layer, d.selection) }
        selectionOpen = true
        showMask = true
    }

    /// Drawing given up: the edit as it was before it began (a part or mask made for it gone),
    /// the strip as it was.
    func cancelDrawing() {
        guard let d = drawing else { return }
        cancelStroke()
        strokes.forget()
        drawing = nil
        selector = nil
        // An edge refined meanwhile (an object's Done before) is kept.
        settings = d.start.keepingMattes(of: settings)
        if !settings.layers.contains(where: { $0.id == d.layer }) { selectedMask = nil }
        showMask = selectionOpen
    }

    // MARK: Remove

    /// What's being marked to remove in Remove (nil while a removal is selected): one finger
    /// marks (tinted red), two zoom and pan; the draw bar holds Object or Brush, Add or Subtract,
    /// Remove, Undo (a step of the marking, or the last removal made in it, whole) and Done.
    @Published private(set) var removing: RemovalDraft? {
        didSet {
            guard removing != oldValue else { return }
            // Each area marked starts with Add, and with no steps to undo.
            if removing?.id != oldValue?.id { selectSubtracts = false; brushErases = false; markSteps = [] }
            overlayChanged()
        }
    }
    @Published var removeMarking = RemoveMarking.object {
        didSet {
            guard removeMarking != oldValue else { return }
            endStroke()
            if removeMarking == .object { prepareSelectModel() }
        }
    }
    /// The removals made since Remove started, the last last (the draw bar's Undo takes them back).
    private var removalsMade: [UUID] = []
    /// The removal selected in Remove's chips: its area outlined over the picture, its options in
    /// the draw bar, and marking paused (what was marked dropped). Nil (＋) marks a new one.
    @Published var selectedRemoval: UUID? {
        didSet {
            guard selectedRemoval != oldValue else { return }
            if selectedRemoval != nil { endRemoving() } else if frameTool == .remove { beginRemoving() }
            overlayChanged()
        }
    }
    /// The removals' fills, one at a time (`RemovalFills`), timed in render.log.
    private lazy var fills: RemovalFills = {
        let fills = RemovalFills()
        fills.willChange = { [weak self] in self?.objectWillChange.send() }
        fills.ended = { [weak self] in self?.fillStale(); self?.measureRemovalMasksIfDue() }
        fills.log = { RenderLog.write($0) }
        return fills
    }()
    /// The removal being filled (a new one: its draft's id).
    var filling: UUID? { fills.filling }

    /// Whether anything's marked to remove.
    var hasMarked: Bool { !(removing?.isEmpty ?? true) }
    /// Whether the draw bar's Undo can take back the last removal made since Remove started.
    var canUndoRemoval: Bool {
        filling == nil && removalsMade.last.map { id in settings.removals.contains { $0.id == id } } == true
    }

    /// Marking begins (Remove started, or ＋): Object first, where this iPhone selects objects.
    private func beginRemoving() {
        guard removing == nil, phase == .ready, !readOnly else { return }
        removeMarking = Self.canSelectObjects ? .object : .brush
        removing = RemovalDraft()
        if removeMarking == .object { prepareSelectModel() }
    }

    /// Marking ends (Remove done, or a removal selected): what's marked and not removed dropped.
    private func endRemoving() {
        guard removing != nil else { return }
        endStroke()
        strokes.forget()
        removing = nil
        selector = nil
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

    /// The draw bar's Undo: the marking's last step, or with none, the last removal made here.
    var canUndo: Bool { canUndoMark || canUndoRemoval }

    func undo() {
        if undoMark() { Haptics.reset() } else { undoRemoval() }
    }

    /// What's marked cleared, to mark again.
    func clearMarked() {
        guard hasMarked, !selecting else { return }
        Haptics.reset()
        endStroke()
        strokes.forget()
        removing = RemovalDraft()
    }

    /// Remove: what's marked filled (`RemovalFills`), then a removal in the edit; marking starts
    /// again.
    func removeMarked() {
        let key = target.key
        guard let draft = removing, !draft.isEmpty, !selecting, !measuringRemovalMasks, let source else { return }
        fills.fillNew(draft, source: source, settings: settings, done: { [weak self] filled in
            guard let self, let area = filled.area else { return }
            if let png = area.png { saveDrawn(area.file, png: png, of: key) }
            queueSave { await $0.saveRemoval(filled.made, of: key) }
            let removal = Removal(kind: draft.kind, area: area.file, patch: filled.made.patch)
            settings.removals.append(removal)
            // Made since Remove started (Undo takes it back), even with a removal selected meanwhile.
            if frameTool == .remove { removalsMade.append(removal.id) }
            if removing == draft { removing = RemovalDraft() }
        }, failed: fillFailed)
    }

    /// The draw bar's Undo: the last removal made since Remove started taken out, whole.
    func undoRemoval() {
        guard canUndoRemoval, let last = removalsMade.popLast() else { return }
        Haptics.reset()
        settings.removals.removeAll { $0.id == last }
    }

    /// The selected removal's eye: shown, or kept but not rendered, to compare.
    func toggleShown(_ removal: Removal) {
        Haptics.selection()
        settings.toggleRemovalShown(id: removal.id)
    }

    /// The selected removal's Delete: marking a new one next.
    func deleteRemoval(_ removal: Removal) {
        Haptics.reset()
        settings.deleteRemoval(id: removal.id)
    }

    /// Fill Again: its area filled anew over the picture as it is now (the removals before it in).
    func fillAgain(_ removal: Removal) { refill(removal, .again) }

    /// Removals filled at noise reduction other than the edit's filled again, one at a time, once
    /// nothing's dragged.
    private func fillStale() {
        guard phase == .ready, !readOnly, !dragging, !measuringRemovalMasks, let stale = fills.stale(in: settings) else { return }
        refill(stale, .noise)
    }

    private func refill(_ removal: Removal, _ why: RemovalFills.Why) {
        let key = target.key
        guard !measuringRemovalMasks, let source else { return }
        let noise = settings.noise
        fills.fillAgain(removal, why, source: source, settings: settings, done: { [weak self] filled in
            guard let self, why != .noise || settings.noise == noise else { return }
            queueSave { await $0.saveRemoval(filled.made, of: key) }
            settings.setRemovalPatch(filled.made.patch, id: removal.id)
        }, failed: fillFailed)
    }

    private func fillFailed(_ error: Error) {
        log("Removal fill failed: \(Self.described(error))")
        say("Couldn't remove it: \(error.localizedDescription)", .error)
    }

    // MARK: Brush

    /// The brush's radius, a share of the picture's long edge, and how much of it fades out
    /// (0…1); remembered on this iPhone.
    @Published var brushSize = UserDefaults.standard.object(forKey: "brushSize") as? Double ?? MaskBrush.sizeDefault {
        didSet { UserDefaults.standard.set(brushSize, forKey: "brushSize") }
    }
    @Published var brushFeather = UserDefaults.standard.object(forKey: "brushFeather") as? Double ?? MaskBrush.featherDefault {
        didSet { UserDefaults.standard.set(brushFeather, forKey: "brushFeather") }
    }
    /// The brush takes away rather than paints (the draw bar's Erase).
    @Published var brushErases = false

    /// The brush's strokes, and the edit before the one under way (put back if it can't be kept,
    /// or a second finger takes it back).
    private let strokes = BrushStrokes()
    private var beforeStroke: (layer: UUID, selection: UUID, brush: MaskBrush)?

    /// The brush as before the stroke under way.
    private func putBackStroke() {
        guard let b = beforeStroke else { return }
        setBrush(b.brush, layer: b.layer, selection: b.selection)
    }
    /// The brushes' files being saved, in turn: an edit is written after them (`writeVariant`),
    /// so the store never has an edit before its brush's pixels.
    private var drawnSaving: Task<Void, Never>?

    /// A finger down on the picture while a brush is drawn: a stroke starts at `point`
    /// (normalized in the picture as shown, top-left origin).
    func beginStroke(at point: CGPoint) {
        let key = target.key
        guard !readOnly, let t = brushTarget, let source else { return }
        guard strokes.begin(t.brush, key: key, layer: t.layer, selection: t.selection, decodedSize: source.size,
                            size: brushSize, feather: brushFeather, erase: brushErases) else {
            if !strokes.isPainting { say("This brush's strokes aren't on this iPhone yet.", .error) }
            return
        }
        beforeStroke = t
        if removing?.id == t.layer { markStep() }
        setDragging(UUID())
        paintStroke(to: point)
    }

    func paintStroke(to point: CGPoint) {
        // The shown picture is straightened, turned and cropped: back to the decode.
        guard let source,
              let p = strokes.paint(to: EditRenderer.decodedPoint(point, settings: settings, size: source.size, cropShown: true))
        else { return }
        setBrush(p.brush, layer: p.layer, selection: p.selection)
    }

    /// The finger lifted: the stroke kept (its pixels in a file, saved to the library).
    func endStroke() {
        guard let ended = strokes.end() else { return }
        if let (brush, png) = ended.kept {
            if let png, let file = brush.file { saveDrawn(file, png: png, of: ended.key) }
            setBrush(brush, layer: ended.layer, selection: ended.selection)
        } else {
            say("Couldn't keep the stroke.", .error)
            putBackStroke()
        }
        beforeStroke = nil
        setDragging(nil)
    }

    /// The draw bar's Undo and Redo: the brush's strokes since drawing began, one at a time.
    var canUndoStroke: Bool { brushTarget.map { strokes.canUndo($0.brush, layer: $0.layer, selection: $0.selection) } ?? false }
    var canRedoStroke: Bool { brushTarget.map { strokes.canRedo($0.brush, layer: $0.layer, selection: $0.selection) } ?? false }

    func undoStroke() { stepStroke(strokes.undo) }
    func redoStroke() { stepStroke(strokes.redo) }

    private func stepStroke(_ step: (MaskBrush?, UUID, UUID) -> MaskBrush?) {
        guard let t = brushTarget, let brush = step(t.brush, t.layer, t.selection) else { return }
        Haptics.selection()
        setBrush(brush, layer: t.layer, selection: t.selection)
    }

    /// A second finger came (to zoom or pan), or drawing's given up: the stroke taken back.
    func cancelStroke() {
        guard strokes.isPainting else { return }
        strokes.cancel()
        putBackStroke()
        // Taken back: not a step.
        if removing != nil { _ = markSteps.popLast() }
        beforeStroke = nil
        setDragging(nil)
    }

    private func saveDrawn(_ file: MaskFile, png: Data, of key: String) {
        queueSave { await $0.saveDrawn(file, png: png, of: key) }
    }

    /// Files of the photo saved in turn, ahead of the edits that refer to them (`drawnSaving`).
    private func queueSave(_ save: @escaping @Sendable (LightsmithLibrary) async -> Void) {
        guard let library = AppLibrary.shared.library else { return }
        let before = drawnSaving
        drawnSaving = Task { await before?.value; await save(library) }
    }

    // MARK: Select Object

    /// Taps and strokes leave out of the object (the draw bar's Subtract) rather than add to it.
    @Published var selectSubtracts = false
    /// Vision asked: the next tap or stroke waits.
    @Published private(set) var selecting = false
    /// Vision's selection model on this iPhone (`SmartSelector.prepare`): got when an object's
    /// drawing begins, before the first tap (the first time, a download). Selecting waits for it.
    enum SelectModel: Equatable { case unknown, getting, ready, failed(String) }
    @Published private(set) var selectModel: SelectModel = EditorModel.selectModelReady ? .ready : .unknown
    /// Whether the model's been got since Lightsmith opened, and the getting under way (shared by
    /// the editors; one that failed is tried again).
    private static var selectModelReady = false
    private static var preparing: Task<Void, Error>?
    /// An object's edge being refined (`matte`).
    @Published private(set) var matting = false
    /// Smart select over this photo (a `SmartSelector`), made at a drawing's first tap and let go
    /// when it ends.
    private var selector: AnyObject?
    /// Objects to matte once the one being matted is, in turn.
    private var matteWaiting: [(layer: UUID, selection: UUID)] = []
    /// Objects whose edge couldn't be refined on this photo: not tried again each time they're
    /// picked.
    private var unmattable: Set<MaskFile> = []
    /// How long refining an object's edge may take on the iPhone (docs/MASKS-PLAN.md: about 30 s):
    /// one taking longer is said so in the log.
    static let mattingCeiling: TimeInterval = 30

    /// A tap on the picture at `point` (normalized in the picture as shown) while an object's
    /// drawn: the first selects what's there; then it adds to the last object, or with Subtract
    /// leaves out what's there.
    func selectTap(at point: CGPoint) {
        selectAdding { object, decode, subtracts in object.adding(.init(decode(point), included: !subtracts)) }
    }

    /// A stroke painted on the picture (normalized in the picture as shown; `width` a share of
    /// its width as shown), over an object or around it: the object added, or with Subtract what
    /// it's over left out.
    func selectStroke(_ points: [CGPoint], width: Double) {
        guard let first = points.first, let size = source?.size else { return }
        selectAdding { object, decode, subtracts in
            // The width measured in the decode, through the crop, straighten and turns.
            let a = decode(first), b = decode(CGPoint(x: first.x + width, y: first.y))
            let w = hypot((b.x - a.x) * size.width, (b.y - a.y) * size.height) / max(size.width, size.height)
            return object.adding(MaskSelected.Stroke(points.map(decode), width: w), included: !subtracts)
        }
    }

    /// The object being drawn with what `make` adds (given it, how a point as shown goes to the
    /// decode, and whether it's Subtract), selected; Subtract on nothing selected does nothing.
    private func selectAdding(_ make: (MaskSelected, (CGPoint) -> CGPoint, Bool) -> MaskSelected) {
        guard let t = selectTarget, let source, !(selectSubtracts && t.selected.isEmpty) else { return }
        let settings = self.settings, size = source.size
        select(make(t.selected, { EditRenderer.decodedPoint($0, settings: settings, size: size, cropShown: true) }, selectSubtracts),
               layer: t.layer, selection: t.selection, session: t.session)
    }

    /// The object being selected emptied: the next tap or stroke starts it again.
    func startSelectionOver() {
        guard let t = selectTarget, !t.selected.isEmpty, !selecting else { return }
        Haptics.reset()
        setSelected(MaskSelected(), layer: t.layer, selection: t.selection)
        selectSubtracts = false
    }

    /// Gets Vision's selection model, unless it's here or being got: the draw bar says so, and
    /// render.log has how long it took or why it failed. Its Retry, after a failure.
    func prepareSelectModel() {
        #if compiler(>=6.4)
        guard #available(iOS 27, *), !Self.selectModelReady, selectModel != .getting else { return }
        selectModel = .getting
        let task = Self.preparing ?? Task { try await SmartSelector.prepare() }
        Self.preparing = task
        let started = Date()
        RenderLog.write("selection model: getting")
        Task {
            do {
                try await task.value
                Self.selectModelReady = true
                RenderLog.write(String(format: "selection model: ready in %.1f s", Date().timeIntervalSince(started)))
                selectModel = .ready
            } catch {
                if Self.preparing == task { Self.preparing = nil }
                let line = "selection model: failed after \(Int(Date().timeIntervalSince(started))) s: \(Self.described(error))"
                RenderLog.write(line)
                log(line)
                selectModel = .failed(error.localizedDescription)
            }
        }
        #endif
    }

    /// An error with its domain, code and what's under it, for the logs.
    private static func described(_ error: Error) -> String {
        let ns = error as NSError
        var text = "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
        if let under = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            text += " (under it: \(under.domain) \(under.code): \(under.localizedDescription))"
        }
        return text
    }

    /// Asks Vision for `next` (`SmartSelector`, made at the first tap from the photo's reference
    /// decode) and puts what it selected in the edit, its file kept with the photo; dropped if the
    /// drawing was given up meanwhile (Done waits for it).
    private func select(_ next: MaskSelected, layer: UUID, selection: UUID, session: UUID) {
        #if compiler(>=6.4)
        let key = target.key
        guard #available(iOS 27, *), !readOnly, !selecting, let reading else { return }
        // Not until the model's here (a tap after it failed tries again).
        guard selectModel == .ready else { return prepareSelectModel() }
        selecting = true
        Haptics.selection()
        Task {
            defer { selecting = false }
            do {
                let selector: SmartSelector
                if let kept = self.selector as? SmartSelector {
                    selector = kept
                } else {
                    let picture = try await Background.editor { Result { try reading.picture } }.get()
                    selector = SmartSelector(picture: picture)
                    self.selector = selector
                }
                let started = Date()
                let plane = try await selector.select(next)
                RenderLog.write(String(format: "object selected in %.2f s (%d parts)", Date().timeIntervalSince(started), next.parts.count))
                guard selectTarget?.session == session else { return }
                var made = next
                // Encoded off the main thread.
                if let plane, let (file, png) = await Task.detached(operation: { DrawnMasks.shared.keep(plane) }).value {
                    made.file = file
                    if let png { saveDrawn(file, png: png, of: key) }
                }
                setSelected(made, layer: layer, selection: selection)
            } catch {
                RenderLog.write("object select failed: \(Self.described(error))")
                log("Smart select failed: \(Self.described(error))")
                say("Couldn't select: \(error.localizedDescription)", .error)
            }
        }
        #endif
    }

    /// The open strip's picked part, when it's an object whose edge wasn't refined (the editor
    /// left, or the app put away, before it was): refined now, as on the Mac.
    private func matteIfPicked() {
        guard drawing == nil, tool == .masks, !readOnly, selectionOpen, let item = selectedItem else { return }
        let part = edgeSelection(of: item)
        guard let object = part.selected, object.needsMatting, let file = object.file, !unmattable.contains(file) else { return }
        matte(item.id, part.id)
    }

    /// The object's edge refined (`MaskSelected.matted`, the Subject's model) off the main
    /// thread, and put in the edit unless the object's changed meanwhile. One that can't be is
    /// kept as Vision selected it. Timed in the render log against `mattingCeiling`.
    private func matte(_ layer: UUID, _ selection: UUID) {
        guard !matting else {
            if !matteWaiting.contains(where: { $0 == (layer, selection) }) { matteWaiting.append((layer, selection)) }
            return
        }
        let key = target.key
        guard let source, let object = settings[selected: layer, selection: selection],
              object.needsMatting, let file = object.file else { return }
        matting = true
        say("Refining the edge…", .progress, about: .matting)
        let started = Date()
        Task {
            let made = await Background.editor { Result { try MaskSelected.matted(file, source: source).flatMap { DrawnMasks.shared.keep($0) } } }
            let seconds = Date().timeIntervalSince(started)
            let line = String(format: "object matted in %.1f s%@", seconds, seconds > Self.mattingCeiling ? " (over the ceiling)" : "")
            RenderLog.write(line)
            log(line)
            matting = false
            clearMessage(about: .matting)
            // Then those that waited (each matted only if it still needs it).
            defer {
                let waiting = matteWaiting
                matteWaiting = []
                for w in waiting { matte(w.layer, w.selection) }
            }
            switch made {
            case .success(let (matted, png)?):
                // Selected again meanwhile: that matted instead.
                guard var now = settings[selected: layer, selection: selection], now.file == file else {
                    matte(layer, selection)
                    return
                }
                if let png { saveDrawn(matted, png: png, of: key) }
                now.matted = matted
                settings[selected: layer, selection: selection] = now
            case .success(nil):
                // Its pixels aren't here (a too small one is kept as selected, not nil).
                unmattable.insert(file)
                log("Matting the object failed: its selection's pixels aren't on this iPhone")
                say("Couldn't refine the edge: the selection's pixels aren't on this iPhone yet.", .error)
            case .failure(let error):
                unmattable.insert(file)
                log("Matting the object failed: \(error.localizedDescription)")
                say("Couldn't refine the edge; the selection is kept as it is.", .error)
            }
        }
    }

    /// The selected mask's part whose controls show: `selectedSelection` when the mask has it,
    /// else its first.
    func edgeSelection(of item: MaskItem) -> MaskSelection {
        item.selection(id: selectedSelection)
    }

    /// Adds a part on the region's mask to the item (added or subtracted), and picks it.
    func addSelection(_ region: MaskRegion, mode: MaskSelection.Mode, to item: MaskItem) {
        Haptics.selection()
        adding(region) {
            guard let id = settings.addSelection(region, mode: mode, toLayer: item.id) else { return nil }
            selectedSelection = id
            return (item.id, id)
        }
    }

    func removeSelection(_ selection: MaskSelection, from item: MaskItem) {
        Haptics.reset()
        settings.removeSelection(id: selection.id, fromLayer: item.id)
    }

    func setSelectionMode(_ mode: MaskSelection.Mode, of selection: MaskSelection, in item: MaskItem) {
        settings.setSelectionMode(mode, id: selection.id, inLayer: item.id)
    }

    func invertSelection(_ selection: MaskSelection, in item: MaskItem) {
        settings.toggleSelectionInverted(id: selection.id, inLayer: item.id)
    }

    func invertMask(_ item: MaskItem) { settings.toggleInverted(id: item.id) }

    func duplicateMask(_ item: MaskItem) {
        if let id = settings.duplicateLayer(id: item.id) { selectedMask = id }
    }

    func renameMask(_ item: MaskItem, to name: String) { settings.renameLayer(id: item.id, to: name) }

    func deleteMask(_ item: MaskItem) {
        Haptics.reset()
        settings.removeMaskItem(item)
        selectedMask = nil
    }

    /// The mask tint shown now, if any.
    private var overlay: MaskOverlay? {
        if frameTool == .remove {
            if let id = selectedRemoval {
                guard !showingOriginal, let removal = settings.removals.first(where: { $0.id == id }) else { return nil }
                return MaskOverlay(outlining: removal)
            }
            return removing?.overlay
        }
        if cropping { return nil }
        if tool == .detail { return showBlurMap ? .blurMap : nil }
        if tool == .portrait { return showPortrait && !showingOriginal ? .portrait(person: portraitPerson) : nil }
        guard showMask, tool == .masks, let item = selectedItem else { return nil }
        return MaskOverlay(item)
    }

    /// A mask tint or a colour range shown alone came or went: the picture is redrawn (the edit
    /// is the same, so the sharp zoomed area stays, hidden while either shows).
    private func overlayChanged() {
        requestRender()
        if showsEditAsSaved, detail == nil { scheduleDetail() }
    }
    /// Shows the photo before this edit (press and hold the picture).
    @Published var showingOriginal = false {
        didSet {
            guard showingOriginal != oldValue else { return }
            Haptics.peek()
            pictureChanged()
        }
    }
    /// A full-resolution rendering of the zoomed-in area, drawn over the preview.
    @Published private(set) var detail: (image: UIImage, rect: CGRect)?
    @Published private(set) var preview: UIImage?
    /// The scopes' traces: their own object, so panning (which measures them again for each
    /// step) redraws only the scopes, not the whole editor.
    let scopes = ScopeTraces()
    @Published var scopeZoom: Double = 1 {
        didSet { if scopeZoom != oldValue { requestRender(); scheduleDetail() } }
    }
    /// Whether the scopes are on screen (the editor sets it): measured only then. Turned back on,
    /// they're measured at once rather than at the next change.
    var measuresScopes = true {
        didSet { if measuresScopes, !oldValue { requestRender(); scheduleDetail() } }
    }
    /// White-balance dropper armed: the next tap on the picture sets white balance.
    @Published var pickingNeutral = false

    /// A line over the top of the picture.
    struct Message: Equatable {
        enum Kind {
            /// Work under way ("Setting white balance…"): stays until it's replaced.
            case progress
            /// Something worth knowing: fades after time to read it, or on a tap.
            case note
            /// Something went wrong: fades a little later than a note, or on a tap.
            case error
        }
        /// What it's about, for clearing it when that's done, without clearing something
        /// else said since.
        enum Topic { case whiteBalance, importStock, matting }
        let text: String
        let kind: Kind
        var topic: Topic?
    }
    @Published private(set) var message: Message?
    private var messageTimer: Task<Void, Never>?

    /// Shows `text` over the picture. Notes and errors fade on their own, after time to read
    /// them (`Activity.readingTime`, the same as a finished job's bar).
    private func say(_ text: String, _ kind: Message.Kind = .note, about topic: Message.Topic? = nil) {
        messageTimer?.cancel()
        message = Message(text: text, kind: kind, topic: topic)
        guard kind != .progress else { return }
        let time = Activity.readingTime(text, longer: kind == .error)
        messageTimer = Task { [weak self] in
            try? await Task.sleep(for: time)
            guard !Task.isCancelled else { return }
            self?.message = nil
        }
    }

    private func clearMessage() {
        messageTimer?.cancel()
        message = nil
    }

    /// Clears the message if it's (still) about `topic`.
    private func clearMessage(about topic: Message.Topic) {
        if message?.topic == topic { clearMessage() }
    }

    /// A tap on the message: hides it, unless it's work still under way.
    func dismissMessage() {
        if message?.kind != .progress { clearMessage() }
    }
    let target: EditTarget
    let name: String
    private(set) var source: EditRenderer.Source?
    /// Settings when opened, for Cancel's "discard changes?" and Reset.
    private(set) var opened = EditSettings()
    /// A new edit of this photo (`EditSettings.cleared` at its base exposure, tuned noise
    /// reduction): what Reset goes back to, and what the tool bar's dots compare with.
    private var fresh = EditSettings()
    /// What Auto set when it last ran on this variant, saved with it (`Variant.auto`) for
    /// pasting "based on Auto"; nil if it never ran or Reset cleared it. `openedAuto`: as opened.
    /// A change saves itself like a slider's, even when the sliders end up where they were (Reset
    /// on an edit already back at the start).
    private(set) var autoBaseline: EditSettings? {
        didSet { if autoBaseline != oldValue { scheduleAutosave() } }
    }
    private var openedAuto: EditSettings?

    /// A slider is being dragged: approximate decode changes instead of decoding.
    /// The slider being dragged, if any (`EditSlider`'s id): everything but the picture, the
    /// scopes and that slider fades.
    @Published private(set) var activeSlider: UUID?
    /// Straighten, Vertical or Horizontal is being dragged: the crop frame shows a fine grid.
    @Published var straightening = false
    var dragging: Bool { activeSlider != nil }
    /// The picture is zoomed in.
    @Published private(set) var zoomed = false

    /// The preview's size while zoomed in: what shows, enlarged, until the sharp area comes.
    /// A trial (Dec 14, the ⋯ menu) of its drag times and memory against 1500 px: the enum,
    /// picker and drag-frame logging go once a size is chosen.
    enum ZoomedPreview: String, CaseIterable, Identifiable {
        /// 1500 px, as when not zoomed.
        case standard
        /// 2048 px (an X-T1's 0.42).
        case px2048
        /// Just over half size (an X-T1's 2560 px), where RAW Sharpening and noise reduction
        /// apply (`LibRawBacking.detail`).
        case half

        var id: String { rawValue }
        var title: String {
            switch self {
            case .standard: "1500 px"
            case .px2048: "2048 px"
            case .half: "Over Half Size"
            }
        }
    }
    private static let zoomedPreviewKey = "editor.zoomedPreview"
    @Published var zoomedPreview = ZoomedPreview(rawValue: UserDefaults.standard.string(forKey: EditorModel.zoomedPreviewKey) ?? "")
        ?? .half {
        didSet {
            UserDefaults.standard.set(zoomedPreview.rawValue, forKey: Self.zoomedPreviewKey)
            RenderLog.write("zoomed preview: \(zoomedPreview.title)")
            if zoomed { requestRender() }
        }
    }

    /// The preview decode's long edge (`PhotoEngine.previewLongEdge`): 1500 px, or while zoomed
    /// in `zoomedPreview`'s (over half: `Source.zoomedPreviewLongEdge`). A slider drags at
    /// 1500 px even zoomed in (the engine keeps that decode, with its masks, beside the bigger
    /// one): at half size each frame took 330–560 ms on an iPhone 16. Released, the bigger one
    /// renders.
    private var previewLongEdge: Double {
        let standard = EditAnalysis.decodeLongEdge
        guard zoomed, !dragging, let source else { return standard }
        switch zoomedPreview {
        case .standard: return standard
        case .px2048: return min(2048, Double(max(source.size.width, source.size.height)))
        case .half: return source.zoomedPreviewLongEdge
        }
    }

    /// The engine's and the app's memory, for the render log.
    private var memoryNote: String {
        "engine \(MemoryMeter.mb(engine?.memoryCost ?? 0)), footprint \(MemoryMeter.mb(MemoryMeter.footprint()))"
    }

    /// A drag's preview frames (milliseconds), for one line in the render log at its end.
    private let dragFrames = OSAllocatedUnfairLock(initialState: [Double]())
    /// Whether Auto floats on the picture: not while a slider drags, Before shows, the picture
    /// is zoomed or cropped, the dropper is armed, or in draw mode (unless it's running).
    /// Whether Auto, and Presets beside it, can act now: the photo is ready and Auto isn't running.
    var canActOnPicture: Bool { !autoRunning && phase == .ready }
    var showsAutoOnPicture: Bool {
        preview != nil && (autoRunning
            || !(showingOriginal || dragging || zoomed || pickingNeutral || pickingColour || inDrawMode))
    }
    /// The photo's engine (`PhotoEngine`): the preview, the zoomed-in area, the Stock tool's
    /// thumbnails and the photo's reading. Set once the source is open.
    private var engine: PhotoEngine?
    /// What's measured of the photo (decode, analysis, faces, people, subject, scene, masks,
    /// Auto's scene), shared by the preview, the thumbnails, Masks and Auto.
    private var reading: PhotoReading? { engine?.reading }
    /// Whether the background measuring (`primeReading`) has started.
    private var primed = false
    /// The latest measurements, reused for the sharp zoomed-in area.
    private var analysis: EditAnalysis?

    /// Writes to the app's log (Settings › Log, and the console under "Lightsmith").
    private let log: (String) -> Void

    init(target: EditTarget, name: String, log: @escaping (String) -> Void) {
        self.target = target
        self.name = name
        self.log = log
        AppLibrary.shared.editorOpened()
        // Refined stocks from another device (the Mac's Refinery): in the stock grid as the sync
        // brings them.
        stocksWatch = AppLibrary.shared.$refinedStocksRevision
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    Task { await self.refreshRefinedStocks() }
                }
            }
    }

    private var stocksWatch: AnyCancellable?

    deinit {
        engine?.reading.cancel()
    }

    var hasChanges: Bool { settings != opened }

    func load() async {
        do {
            let raw: URL, saved: EditSettings?
            var notes: [String] = []
            let key = target.key, wanted = target.variant
            guard let library = AppLibrary.shared.library else { throw EditorError.notInLibrary }
            let found = if let wanted { await library.variant(wanted, of: key) } else { await library.mainVariant(of: key) }
            guard let variant = found, !variant.deleted else { throw EditorError.notInLibrary }
            libraryVariant = variant.id
            variantName = variant.name
            watchOtherDevices(key: key)
            // Fetched from Google Drive if it isn't on this iPhone (cache cleared, or kept elsewhere).
            raw = try await AppLibrary.shared.originalFile(for: key, holding: true) { fraction in
                Task { @MainActor [weak self] in self?.downloadProgress = fraction }
            }
            downloadProgress = nil
            saved = variant.isUnedited ? nil : variant.settings
            // An X-Trans RAF is edited from its LibRaw DNG, made now if it isn't cached.
            if LibRawBacking.needsPreparing(raw) { await makeBacking(raw) }
            autoBaseline = variant.auto
            openedAuto = variant.auto
            if variant.isReadOnly {
                readOnly = true
                notes.append("Edited in a newer version of Lightsmith: you can look, but changes here aren't saved.")
            }
            let source = try await Background.editorRAW { () -> Result<EditRenderer.Source, Error> in
                Result {
                    // Warm the film stocks here, off the main thread, before the Stock tool lists them.
                    _ = StockLibrary.all
                    return try EditRenderer.Source(url: raw)
                }
            }.get()
            self.source = source
            let (start, changes) = EditSettings.opening(saved, on: source)
            for change in changes {
                switch change {
                case .beforeFilmStocks:
                    notes.append("Made before film stocks: it opens on Neutral, and Highlights, Shadows, Whites, Blacks and looks start again. Your saved edit stays as it is until you change something.")
                case .madeOnStack:
                    notes.append("This edit was made on a burst stack, which Lightsmith no longer keeps: white balance and noise start again from the single photo.")
                }
            }
            opened = start
            let engine = PhotoEngine(source: source, baseExposure: start.baseExposure)
            // The photo's saved masks (docs/MASKS-PLAN.md M2): never measured again here.
            if let library = AppLibrary.shared.library,
               await library.useSavedMasks(of: key, in: engine.reading, versions: start.maskVersions, saving: !readOnly) {
                maskLog("Edit \(name): masks saved with the photo, used on open")
            }
            self.engine = engine
            // The refined stocks before the first thumbnails, so they're made once.
            if let library = AppLibrary.shared.library { refinedStocks = await library.refinedStocks() }
            fresh = start.cleared
            fresh.noise = source.tunedNoise
            if !notes.isEmpty { say(notes.joined(separator: " ")) }
            phase = .ready
            loadingSettings = true
            settings = start
            loadingSettings = false
            syncAspect()
            if start.needsMasks { findMasks() }
            // Whether it has people (the Portrait tab): its saved masks' say, else people and
            // faces measured first, ahead of the other masks (which then reuse them). Below
            // anything on screen; nothing's measured once the editor's closed (`PhotoReading.cancel`).
            let reading = engine.reading
            Task { [weak self] in
                let found = await Background.prime { reading.hasPeople }
                self?.photoHasPeople = found
            }
            requestRender()
            refreshColourProbe()
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    // MARK: Editing

    /// A slider's drag starts (`slider`, its id) or ends (nil).
    func setDragging(_ slider: UUID?) {
        if (slider == nil) != (activeSlider == nil) {
            RenderLog.write(slider == nil ? "drag ended" : "drag began")
            // The drag's preview frames, on one line (the zoomed preview trial).
            let frames = dragFrames.withLock { f in defer { f = [] }; return f }.sorted()
            if slider == nil, !frames.isEmpty {
                RenderLog.write("drag frames: \(frames.count), " + String(format: "median %.0f ms, 90th %.0f ms, preview %.0f px%@, ",
                                       frames[frames.count / 2], frames[frames.count * 9 / 10],
                                       engine?.previewLongEdge ?? 0, zoomed ? " (zoomed)" : "") + memoryNote)
            }
        }
        activeSlider = slider
        if slider != nil {
            Haptics.prepareNotch()
        } else {
            updateAdjustedTools()
            if unsaved { scheduleAutosave() }
            fillStale()
            requestRender()
            // The sharp area after the release's exact picture (`rendered`), not beside it:
            // together they shared the GPU and each took about a second (Dec 14 log).
            detailAfterPicture = true
            scheduleThumbnails()
            refreshColourProbe()
        }
    }

    /// The owner saw a black frame: marked in the render log (`RenderLog`) with what's open.
    func reportBlackFrame() {
        RenderLog.report("\(name), tool \(tool.rawValue), stock \(settings.stock)")
        Haptics.success()
    }

    /// Developer: the masks plan's baseline timings on this photo (`RenderTimings`,
    /// docs/MASKS-PLAN.md, P0): a few minutes, best left untouched meanwhile. Each line goes to
    /// `RenderLog` as it's measured ("render timings: …"); the report is shown when done.
    func timeRenders(refinements: Bool = false) {
        guard let engine else { return }
        let source = engine.source
        runTiming("render timings") {
            await Background.decode { () -> String in
                // The editor's decodes and pictures go (made again after), so the probe has the room.
                engine.releaseMemory()
                do {
                    if refinements {
                        return try RefinementTimings.measure(source) { RenderLog.write("refinement timings: \($0)") }
                    }
                    return try RenderTimings.measure(source) { RenderLog.write("render timings: \($0)") }
                } catch {
                    RenderLog.write("render timings: failed: \(error)")
                    return "RENDER TIMINGS failed: \(error)"
                }
            }
        }
    }

    /// Runs a timing tool (`label`, for the log): one at a time, the screen kept on (a touch to
    /// wake the phone would be timed with it), its report shown when done.
    private func runTiming(_ label: String, _ body: @escaping () async -> String) {
        guard !timingRenders else { return }
        timingRenders = true
        UIApplication.shared.isIdleTimerDisabled = true
        RenderLog.write("\(label): started on \(name)")
        Task {
            let report = await body()
            RenderLog.write("\(label): done")
            UIApplication.shared.isIdleTimerDisabled = false
            timingRenders = false
            timingReport = report
            Haptics.success()
        }
    }

    /// Time Paste Reading (docs/PRESETS-PLAN.md, B7): how long a paste's reading takes on this
    /// iPhone, outside the editor, on up to 8 photos of the open photo's day (their main
    /// variants). Each is read twice, as `PasteReading` reads a target: with no Auto baseline
    /// (Auto runs; masks from the photo's saved record, else measured), then with the baseline
    /// that made (header and saved masks only). Nothing is saved. Originals not on this iPhone
    /// are downloaded first; the download isn't timed.
    func timePasteReading() {
        let openKey = target.key
        guard let library = AppLibrary.shared.library else { return }
        runTiming("paste reading timings") {
            let items = await library.items
            let names = Dictionary(items.map { ($0.key, $0.name) }, uniquingKeysWith: { a, _ in a })
            let day = items.first { $0.key == openKey }?.captureDate.map { Calendar.current.startOfDay(for: $0) }
            let keys = items.filter { item in
                guard let date = item.captureDate, let day else { return item.key == openKey }
                return Calendar.current.isDate(date, inSameDayAs: day)
            }.map(\.key)
            // The open photo and the ones around it (`items` is in time order).
            let at = keys.firstIndex(of: openKey) ?? 0
            let chosen = Array(keys[max(0, min(at - 3, keys.count - 8))...].prefix(8))
            var lines = ["PASTE READING on \(UIDevice.current.model), \(chosen.count) photos", "name · masks · Auto · baseline there (s)"]
            var totals = (auto: 0.0, there: 0.0, read: 0)
            for key in chosen {
                guard let variant = await library.mainVariant(of: key) else { continue }
                let name = names[key] ?? key
                do {
                    // Downloaded if it isn't on this iPhone (before the clock starts: `read` times itself).
                    let raw = try await AppLibrary.shared.originalFile(for: key, refreshing: false)
                    let saved = await library.savedMeasurements(of: key) != nil
                    var bare = variant
                    bare.auto = nil
                    let first = try await PasteReading.read(bare, of: key, raw: raw, library: library, auto: true, saving: false)
                    var based = variant
                    based.auto = first.newAuto ?? variant.auto
                    let second = try await PasteReading.read(based, of: key, raw: raw, library: library, auto: true, saving: false)
                    totals.auto += first.seconds
                    totals.there += second.seconds
                    totals.read += 1
                    let line = String(format: "%@ · %@ · %.1f · %.2f", name, saved ? "saved" : "measured", first.seconds, second.seconds)
                    lines.append(line)
                    RenderLog.write("paste reading timings: \(line)")
                } catch {
                    lines.append("\(name) · failed: \(error.localizedDescription)")
                }
            }
            let n = Double(max(totals.read, 1))
            lines.append(String(format: "average · Auto %.1f s · baseline there %.2f s", totals.auto / n, totals.there / n))
            return lines.joined(separator: "\n")
        }
    }

    /// `timeRenders` is running.
    @Published private(set) var timingRenders = false
    /// The last `timeRenders` report, shown until dismissed.
    @Published var timingReport: String?

    /// Every slider back to its start (brightness match, tuned noise reduction).
    func reset() {
        if settings != fresh { Haptics.reset() }
        autoBaseline = nil
        settings = fresh
        syncAspect()
    }

    func undoChanges() {
        if settings != opened { Haptics.reset() }
        autoBaseline = openedAuto
        settings = opened
        syncAspect()
    }

    /// Whether the tool's Reset would change anything (Masks: the selected mask; Color: the page).
    var canReset: Bool {
        switch panelTool {
        case .masks, .color, .portrait: return resettingShown(settings) != settings
        default: return settings.differs(in: panelTool.part, from: fresh)
        }
    }

    /// What the tool's Reset names: Masks, the selected mask; Color, the page shown.
    var resetName: String {
        switch panelTool {
        case .masks: return selectedItem?.title ?? tool.rawValue
        case .color: return colorPage.rawValue
        case .portrait where portraitSelected != nil: return "Person"
        default: return panelTool.rawValue
        }
    }

    /// Whether a Color page's values differ from a new edit's (its chip's dot).
    func isAdjusted(_ page: ColorPage) -> Bool { resetting(page, settings) != settings }

    /// The tool's Reset button: its values back to a new edit's; Masks, the selected mask's only; Color, the page shown.
    func resetTool() {
        Haptics.reset()
        settings = resettingShown(settings)
        if cropping { syncAspect() }
    }

    /// `s` with what the tool's Reset covers as a new edit has it: the selected mask, the Color
    /// page shown, or the whole tool.
    private func resettingShown(_ s: EditSettings) -> EditSettings {
        switch panelTool {
        case .masks: return resettingSelectedMask(s)
        case .color: return resetting(colorPage, s)
        case .portrait:
            // A person selected: their own values only (they follow All again).
            var s = s
            if let person = portraitSelected?.key { s.resetPortrait(person: person) } else { s.resetPortrait() }
            return s
        default:
            var s = s
            s.copy(panelTool.part, from: fresh)
            return s
        }
    }

    /// `s` with one Color page's values as a new edit has them.
    private func resetting(_ page: ColorPage, _ s: EditSettings) -> EditSettings {
        var s = s
        switch page {
        case .basic:
            // The whole tool, then the other pages put back.
            var (grading, studio) = (s.colorGrading, s.colorStudio)
            studio.density = 0
            s.copy(.color, from: fresh)
            (s.colorGrading, s.colorStudio) = (grading, studio)
        case .ranges: s.colorStudio.ranges = []
        case .wheels:
            s.colorGrading = fresh.colorGrading
            s.colorStudio.master = ColorGrading.Wheel()
        }
        return s
    }

    /// `s` with the selected mask's adjustments at none; the layer stays.
    private func resettingSelectedMask(_ s: EditSettings) -> EditSettings {
        var s = s
        if let item = selectedItem { s.resetMaskItem(item) }
        return s
    }

    /// A tap on the picture with the dropper armed. `point` is normalized in the shown image.
    func pickNeutral(at point: CGPoint) {
        pickingNeutral = false
        guard let source else { return }
        // The shown image is straightened, rotated (and cropped unless the crop tool is open): map back
        // to the decoded image.
        let decodedPoint = EditRenderer.decodedPoint(point, settings: settings, size: source.size, cropShown: !cropping)
        let current = settings
        say("Setting white balance…", .progress, about: .whiteBalance)
        Task {
            let wb = await Background.editorRAW { EditRenderer.neutralWhiteBalance(source, at: decodedPoint, settings: current) }
            if let wb {
                Haptics.success()
                settings.temperature = wb.temperature
                settings.tint = wb.tint
                clearMessage(about: .whiteBalance)
            } else {
                Haptics.warning()
                say("Too dark or too bright there. Tap something light grey or white.", about: .whiteBalance)
            }
        }
    }

    // MARK: Auto

    /// Auto is working out its values (`AutoAdjust`, `docs/AUTO-PLAN.md`).
    @Published private(set) var autoRunning = false
    /// What Auto is doing now ("Reading the light"), while it runs.
    @Published private(set) var autoStage: String?
    /// What the last Auto read and set, for its details sheet.
    @Published private(set) var autoReport: AutoReport?

    struct AutoReport {
        let seconds: Double
        /// The light and content read, strongest first, with confidence 0…1.
        let scene: [(name: String, weight: Double)]
        let changes: [AutoAdjust.Change]
        /// Why: one line per decision.
        let notes: [String]
        /// False when the edit changed while Auto worked and its values weren't applied.
        let applied: Bool
    }
    /// The edit before the last Auto and what Auto made of it: while the settings are still
    /// Auto's, the button undoes it; once anything changes, it solves again.
    /// `baseline`: the Auto baseline before it, back with Undo Auto.
    private var autoUndo: (before: EditSettings, after: EditSettings, baseline: EditSettings?)?
    var canUndoAuto: Bool { autoUndo?.after == settings }

    /// Auto, or Undo Auto right after it.
    func auto() {
        if canUndoAuto, let before = autoUndo?.before {
            Haptics.reset()
            autoBaseline = autoUndo?.baseline
            settings = before
            autoUndo = nil
            return
        }
        guard !autoRunning, phase == .ready, let source else { return }
        autoRunning = true
        guard let reading else { return }
        // Auto's scene and the masks (for the regions, A5) come from the shared reading, primed
        // in the background since the editor opened: with both measured, only the solve and
        // the regions are left.
        let before = settings, name = self.name
        let finding = masksFound()
        autoStage = "Starting"  // until the solve's first stage, a moment
        // Stages arrive from Auto's thread; only while it's still running.
        let progress: AutoAdjust.Progress = { stage in
            Task { @MainActor [weak self] in if self?.autoRunning == true { self?.autoStage = stage } }
        }
        Task {
            let t0 = Date()
            let solved = await Background.editor {
                Result { () throws -> AutoAdjust.Result in
                    progress("Analyzing…")
                    return try reading.solveAuto(from: before, progress: progress)
                }
            }
            if case .finding = masks { autoStage = "Finding masks" }
            let found = await finding?.value
            // The regions measure the sky in Auto's picture: a small render, kept off the main thread.
            let result = await Background.editor {
                solved.map { r in found.map { r.withRegions($0, progress: progress) } ?? r }
            }
            autoRunning = false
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
                // A slider moved while Auto worked: keep the change rather than overwrite it.
                guard settings == before else {
                    autoReport = report(false)
                    log(String(format: "Edit %@: Auto (%.2f s) not applied: the edit changed meanwhile", name, seconds))
                    return
                }
                autoReport = report(true)
                Haptics.success()
                autoUndo = (before, result.settings, autoBaseline)
                // Set before the settings, so the autosave they start writes it too.
                autoBaseline = result.settings
                settings = result.settings
                log(String(format: "Edit %@: Auto in %.2f s: %@", name, seconds, result.notes.joined(separator: "; ")))
            case .failure(let error):
                Haptics.warning()
                say("Auto didn't work on this photo.", .error)
                log("Edit \(name): Auto failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Colour editor

    /// Whose colour editor a Ranges page shows: the photo's (Color › Ranges), or a mask's (its
    /// Color Tools › Ranges, `maskStudioLayer`).
    private enum RangesTarget: Equatable { case photo, mask(UUID) }

    /// The Ranges page showing, nil when none is.
    private var rangesTarget: RangesTarget? {
        if frameTool == nil, tool == .color, colorPage == .ranges { return .photo }
        return maskStudioLayer.map { .mask($0) }
    }
    /// The Ranges page last shown: left (another tab, page, section or mask), the dropper and
    /// the range's Selection strip close.
    private var shownRangesTarget: RangesTarget?

    private func rangesPageChanged() {
        let target = rangesTarget
        guard target != shownRangesTarget else { return }
        shownRangesTarget = target
        pickingColour = false
        rangeSelectionOpen = false
        showRange = false
        refreshColourProbe()
    }

    /// The layer whose ranges the Masks tool shows: the selected mask's, while its Color Tools'
    /// Ranges show.
    private var maskStudioLayer: UUID? {
        guard frameTool == nil, tool == .masks, let item = selectedItem, item.main.region.hasColorTools,
              !sectionTabs || shownMaskSection(of: Self.maskSections(of: item.main.region)) == Self.colorToolsSection,
              maskColorPage == .ranges else { return nil }
        return item.id
    }

    /// Where in the edit the Ranges page's colour editor is: the mask's, else the photo's. Worked
    /// out once per redraw by `RangeControls`, whose sliders bind through it.
    var editStudio: WritableKeyPath<EditSettings, ColorStudio> {
        maskStudioLayer.map { \EditSettings.[layer: $0].colorStudio } ?? \.colorStudio
    }

    /// The colour editor the Ranges page edits: the photo's, or the selected mask's.
    private var studio: ColorStudio {
        get { settings[keyPath: editStudio] }
        set { settings[keyPath: editStudio] = newValue }
    }

    /// The Ranges page's selected range (`ColorStudio.ranges`).
    @Published var selectedRange: UUID? {
        // Shown alone: the other range's colours now.
        didSet {
            guard selectedRange != oldValue else { return }
            // Its sliders are replaced mid-drag (as for `tool`).
            if dragging { setDragging(nil) }
            if showRange { overlayChanged() }
        }
    }

    /// The selected range's Selection strip is open (as a mask's, `selectionOpen`): the hue
    /// strip, Width and Falloff show, and the range alone with them.
    @Published var rangeSelectionOpen = false {
        didSet {
            guard rangeSelectionOpen != oldValue else { return }
            // Its sliders come or go mid-drag (as for `tool`).
            if dragging { setDragging(nil) }
            showRange = rangeSelectionOpen
        }
    }
    /// The Selection strip's eye: the picture shows only what the selected range takes (as a
    /// mask's `showMask`).
    @Published var showRange = false {
        didSet { if showRange != oldValue { overlayChanged() } }
    }

    /// The colour dropper armed (Ranges): the next tap on the photo selects the range that takes
    /// that colour, or makes one round it.
    @Published var pickingColour = false {
        didSet { if pickingColour != oldValue, showRange { overlayChanged() } }
    }

    /// The picture shows only what the selected range takes (`ColorStudio.showing`): the eye on,
    /// a range selected, and not while picking a colour (that needs the colours) or Before.
    var showsRange: Bool {
        rangesTarget != nil && showRange && !pickingColour && !showingOriginal
            && selectedRange.map { studio[range: $0] != nil } == true
    }

    /// The wheel whose Hue, Saturation and Luminance sliders show on the Wheels page.
    @Published var selectedWheel = WheelChoice.midtones
    enum WheelChoice: String, CaseIterable, Identifiable {
        case offset = "Offset", shadows = "Shadows", midtones = "Midtones", highlights = "Highlights"
        var id: String { rawValue }
        var range: ColorGrading.Range? {
            switch self {
            case .offset: return nil
            case .shadows: return .shadows
            case .midtones: return .midtones
            case .highlights: return .highlights
            }
        }
    }

    /// The picture as the colour editor gets it (`EditSettings.colourEditorInput`; a mask's, without
    /// the mask's own either, which comes before the photo's), small, in linear sRGB: what the
    /// colour dropper picks, and the photo's hues under the hue strip.
    private var colourProbe: (settings: EditSettings, pixels: LinearPixels)?
    /// The settings of the probe being rendered, so the same one isn't started again.
    private var colourProbePending: EditSettings?
    private var colourProbeTask: Task<Void, Never>?

    private func refreshColourProbe(retry: Bool = true) {
        guard rangesTarget != nil, phase == .ready, !dragging, let engine else { return }
        let s = settings.colourEditorInput(withoutLayer: maskStudioLayer)
        guard colourProbe?.settings != s, colourProbePending != s else { return }
        colourProbeTask?.cancel()
        colourProbePending = s
        let masks = masks.masks
        colourProbeTask = Task { [weak self] in
            let read = await Background.editor { () -> (pixels: LinearPixels, hues: [Double])? in
                (engine.render(PhotoEngine.RenderRequest(settings: s, masks: masks, scopes: false, interactive: false))?.image)
                    .flatMap { LinearPixels($0, longEdge: 360) }
                    .map { ($0, $0.hueHistogram()) }
            }
            guard let self, !Task.isCancelled else { return }
            colourProbePending = nil
            if let read {
                colourProbe = (s, read.pixels)
                if photoHues != read.hues { photoHues = read.hues }
            } else {
                // Not the old picture's colours for the new one: none until read (the dropper says so),
                // and one more try shortly.
                colourProbe = nil
                guard retry else { return }
                try? await Task.sleep(for: .milliseconds(500))
                refreshColourProbe(retry: false)
            }
        }
    }

    /// The photo's colours by hue (`LinearPixels.hueHistogram`), under the Selection strip's hue strip.
    @Published private(set) var photoHues: [Double] = []

    /// A tap on the photo with the colour dropper: the range that takes the colour there most, or a
    /// new one round it, selected, its Selection strip open.
    func pickColour(at point: CGPoint) {
        pickingColour = false
        guard let linear = colourProbe?.pixels.color(at: point) else {
            say("The photo's colours aren't read yet. Try again in a moment.")
            return
        }
        if let taking = studio.range(taking: linear) {
            Haptics.selection()
            selectedRange = taking.id
            rangeSelectionOpen = true
        } else {
            guard let picked = ColorRange.picked(linear: linear) else {
                Haptics.warning()
                say("That's nearly grey: tap something with some colour.")
                return
            }
            // Its selection open (`addRange`).
            guard addRange(picked) else { return }
            Haptics.success()
        }
    }

    /// Adds a range and selects it; false (and says so) when the editor is full.
    @discardableResult
    func addRange(_ range: ColorRange) -> Bool {
        guard studio.append(range) else {
            Haptics.warning()
            say("The editor holds \(ColorStudio.maxRanges) ranges. Delete one first.")
            return false
        }
        selectedRange = range.id
        // A new range is dialled in first.
        rangeSelectionOpen = true
        return true
    }

    /// A copy of a range to change apart (a range chip's menu, as on the Mac).
    func duplicateRange(_ id: UUID) {
        guard let range = studio[range: id] else { return }
        addRange(range.duplicated)
    }

    func deleteRange(_ id: UUID) {
        let next = studio.removeRange(id)
        if selectedRange == id { selectedRange = next }
    }

    // MARK: Refined stocks

    /// The library's refined stocks, for the stock grid (made in the Mac's Refinery).
    @Published private(set) var refinedStocks: [RefinedStock] = []

    func refreshRefinedStocks() async {
        guard let library = AppLibrary.shared.library else { return }
        let stocks = await library.refinedStocks()
        guard stocks != refinedStocks else { return }
        refinedStocks = stocks
        thumbnailsFor = nil
        scheduleThumbnails()
    }

    // MARK: Film

    /// Imported `.cube` tables: custom stocks.
    @Published private(set) var customLooks: [CustomLookRef] = CustomLooks.shared.list()

    /// Imports a `.cube` file (from the file picker) and uses it as a custom stock.
    func importStock(from url: URL) {
        if let ref = importCube(url) { settings = StockChoice.custom(ref).applied(to: settings) }
    }

    private func importCube(_ url: URL) -> CustomLookRef? {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let ref = try CustomLooks.shared.importCube(from: url)
            customLooksChanged()
            clearMessage(about: .importStock)
            log("Imported look \(ref.name) (\(ref.id))")
            return ref
        } catch {
            say("Couldn't import \(url.lastPathComponent): \(error.localizedDescription)", .error, about: .importStock)
            return nil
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

    /// The Stock tool's pictures: this photo through each stock (`StockChoice.id`), small, with
    /// the edit's other settings. Made when the tool is open and the sliders are still.
    @Published private(set) var stockThumbnails: [String: UIImage] = [:]
    /// The settings (stock aside) the thumbnails were made with.
    private var thumbnailsFor: EditSettings?
    private var thumbnailTask: Task<Void, Never>?

    private func scheduleThumbnails() {
        guard tool == .stock, !dragging, phase == .ready, let engine else { return }
        // The stock aside: what every thumbnail shares. Intensity stays, since a stock picked
        // keeps it: each thumbnail is what tapping it gives.
        var key = settings
        (key.stock, key.look) = (StockLibrary.standardID, nil)
        guard key != thumbnailsFor else { return }
        let choices = StockLibrary.all.map { StockChoice.stock($0.id) } + refinedStocks.map { StockChoice.refined($0.version) }
            + customLooks.map { StockChoice.custom($0) }
        // The first set at once; later ones wait for the sliders to settle.
        let settle = stockThumbnails.isEmpty ? nil : Duration.milliseconds(300)
        thumbnailTask?.cancel()
        thumbnailTask = Task { [weak self] in
            if let settle { try? await Task.sleep(for: settle) }
            guard !Task.isCancelled else { return }
            let started = Date()
            let images = await Background.editor { engine.stockThumbnails(settings: key, choices: choices) }
            guard let self, !Task.isCancelled else { return }
            thumbnailsFor = key
            stockThumbnails = images.mapValues { UIImage(cgImage: $0) }
            log(String(format: "Edit %@: %d stock thumbnails in %.2f s", name, images.count, Date().timeIntervalSince(started)))
            primeReading()
        }
    }

    /// The edit uses an imported look this device doesn't have (removed, or imported elsewhere).
    var customLookMissing: Bool {
        guard let ref = settings.look else { return false }
        return !customLooks.contains(ref)
    }

    // MARK: Crop

    /// The crop's aspect: Original (the photo's own) until another is picked.
    @Published var aspect = CropAspect.original
    /// Fixed aspects run portrait (taller than wide) when true.
    @Published var cropPortrait = false

    /// Picks an aspect and fits the largest crop of it, centred, in the picture as it shows.
    func setAspect(_ a: CropAspect) {
        if a != aspect { Haptics.selection() }
        aspect = a
        guard let source,
              let crop = a.centredCrop(imageSize: settings.orientedSize(source.size), portrait: cropPortrait) else { return }
        settings.shownCrop = crop
    }

    /// A quarter turn anticlockwise. The crop turns with the picture, so a fixed aspect swaps
    /// between portrait and landscape.
    func rotateLeft() {
        Haptics.tick()
        settings.rotateLeft()
        if aspect.ratio != nil, aspect != .square { cropPortrait.toggle() }
    }

    /// Flips the picture left to right as it shows.
    func mirror() {
        Haptics.tick()
        settings.mirrorShown()
    }

    /// `aspect` and `cropPortrait` worked out from the crop: on opening, and whenever the crop
    /// or rotation is replaced at once (Reset, Undo Changes), so a locked aspect never runs
    /// against the crop it locks.
    private func syncAspect() {
        guard let source else { return }
        // Aspects are of the picture as it shows (on its side when rotated).
        (aspect, cropPortrait) = CropAspect.matching(settings.shownCrop, imageSize: settings.orientedSize(source.size))
    }

    /// Normalized width / height the crop frame keeps while dragging, nil for free.
    func cropAspect(imageSize: CGSize) -> Double? {
        aspect.frameAspect(imageSize: imageSize, portrait: cropPortrait)
    }

    // MARK: Reading

    /// After the first paint (the preview, and the Stock tool's thumbnails if it's open):
    /// measures the rest of the photo in the background, so Masks and Auto find it ready.
    /// Skipped in Low Power Mode (each piece is still measured when first needed).
    private func primeReading() {
        guard !primed, let reading else { return }
        primed = true
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        let name = self.name
        Task {
            let t0 = Date()
            await Background.prime {
                // Giving way to the preview's renders while a slider drags.
                reading.prime([.analysis, .faces, .people, .subject, .scene], yielding: true)
                reading.prime([.masks, .autoScene], yielding: true)
            }
            log(String(format: "Edit %@: photo read in the background in %.2f s: %@", name, Date().timeIntervalSince(t0),
                       reading.timings))
        }
    }

    // MARK: Masks

    /// Measures people (Vision) and the scene (Core ML) once per photo, in the background.
    func findMasks() { _ = masksFound() }

    /// The masks being found (or found): started on first use, shared by the Masks tool and Auto.
    private var masksTask: Task<EditMasks?, Never>?

    private func masksFound() -> Task<EditMasks?, Never>? {
        if let masksTask { return masksTask }
        guard let reading else { return nil }
        masks = .finding
        let name = self.name, versions = settings.maskVersions
        let task = Task { () -> EditMasks? in
            let t0 = Date()
            // On the concurrent queue: the reading may already be measuring them (`primeReading`),
            // and waiting for it mustn't hold up the editor's RAW queue (zoomed renders).
            // A library photo's saved masks (fetched if this iPhone has no copies yet), else
            // measured and saved with the photo (every variant, device and export then uses
            // them), and used as saved.
            let library = AppLibrary.shared.library
            let measured: Result<EditMasks, Error>
            let key = target.key
            if let library {
                let saving = !readOnly
                do {
                    measured = .success(try await library.editorMasks(of: key, reading: reading, saving: saving,
                                                                      versions: versions))
                } catch {
                    measured = .failure(error)
                }
            } else {
                measured = await Background.editor { Result { try reading.masks } }
            }
            guard case .success(let result) = measured else {
                if case .failure(let error) = measured {
                    masks = .failed(error.localizedDescription)
                    log("Edit \(name): masks failed: \(error.localizedDescription)")
                }
                // A zoomed render waiting for them goes ahead (measuring them itself).
                if detailWaiting { scheduleDetail() }
                return nil
            }
            masks = .found(result)
            loadedMaskVersions = versions
            loadedRemovals = nil
            inHand = (versions, nil)
            let cover = MaskRegion.allCases
                .map { String(format: "%@ %.0f%%", $0.rawValue, (result.coverage($0) ?? 0) * 100) }
                .joined(separator: ", ")
            maskLog(String(format: "Edit %@: masks in %.2f s: %@%@", name, Date().timeIntervalSince(t0), cover,
                       result.sceneError.map { " (scene masks failed: \($0))" } ?? ""))
            log("Edit \(name): mask timings: \(result.timings)")
            pictureChanged()
            // An undo or redo while they loaded named other versions, or the edit has removals:
            // those masks, now.
            if settings.maskVersions != versions || settings.removalMasksKey != nil { reloadMasks() }
            return result
        }
        masksTask = task
        return task
    }

    /// Mask events in the app's log and `render.log` (with the library's unsent writes), so a
    /// device run shows whether saved masks were used and sent.
    private func maskLog(_ line: String) {
        log(line)
        let library = AppLibrary.shared.library
        Task {
            let pending = await library?.pendingWriteCount ?? 0
            RenderLog.write("\(line) [library writes waiting: \(pending)]")
        }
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
    /// before a Regenerate, or back again), or other removals (docs/REMOVE-PLAN.md, "Masks after a
    /// removal": a removed person out of People and the Subject). Saved ones at once; masks with
    /// removals not saved yet are measured only once no fill is under way and draw mode has ended
    /// (never alongside LaMa), the photo's until then. While the masks are still loading, they
    /// check when they're in (`masksFound`).
    private func reloadMasks() {
        let key = target.key
        guard masks.masks != nil, let library = AppLibrary.shared.library,
              let source else { return }
        let s = settings, versions = s.maskVersions, removed = s.removalMasksKey
        loadedMaskVersions = versions
        loadedRemovals = removed
        // Never alongside LaMa: not while a fill's under way or more are waiting (a change of noise
        // reduction fills every removal again, each one's patch landing here); after the last.
        let measuring = removed != nil && frameTool != .remove && filling == nil && fills.stale(in: s) == nil && !readOnly
        // Marked now, not in the task: the next fill (`fillStale`, later in this change) waits.
        if measuring { measuringRemovalMasks = true }
        Task {
            let t0 = Date()
            let found = await library.editMasks(of: key, settings: s, measuring: measuring, source: source)
            if measuring {
                measuringRemovalMasks = false
                // A fill that waited for them.
                fillStale()
                maskLog(String(format: "Edit %@: masks with %d removals %@ (%.2f s)", name, s.renderedPatches.count,
                               found?.removals == nil ? "couldn't be measured" : "measured", Date().timeIntervalSince(t0)))
            }
            guard let found else {
                maskLog("Edit \(name): masks at \(versions) couldn't be read; the ones in hand stay")
                say("Couldn't load the masks this edit was made on.", .error)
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

    /// Masks with the edit's removals that waited for the fills and Remove: measured now.
    private func measureRemovalMasksIfDue() {
        guard settings.removalMasksKey != nil, inHand?.removals != settings.removalMasksKey, frameTool != .remove, filling == nil else { return }
        reloadMasks()
    }

    /// Regenerate Masks (docs/MASKS-PLAN.md M3, R6): the photo's auto masks measured again and
    /// saved for every variant; `groups` only (a part's, People's: the person, skin and faces), or
    /// all. Every mask on those groups moves, in every variant (`MaskRegion.maskGroup`).
    /// Undo Changes and Undo Auto go back to the masks before. Not while masks are being found.
    var canRegenerateMasks: Bool {
        guard !readOnly, source != nil else { return false }
        if case .finding = masks { return false }
        return !regeneratingMasks
    }

    @Published private(set) var regeneratingMasks = false

    func regenerateMasks(_ groups: Set<String>? = nil) {
        let key = target.key, variant = target.variant
        guard canRegenerateMasks, let library = AppLibrary.shared.library,
              let source else { return }
        regeneratingMasks = true
        let previous = masks, previousTask = masksTask
        masks = .finding
        let name = self.name
        Task { () -> EditMasks? in
            defer { regeneratingMasks = false }
            let t0 = Date()
            do {
                let (result, before) = try await library.regenerateMasks(of: key, groups: groups, source: source, editing: variant)
                // The edits to go back to keep the masks they were made on; this one moves on.
                opened = opened.pinningMasks(before)
                openedAuto = openedAuto?.pinningMasks(before)
                autoBaseline = autoBaseline?.pinningMasks(before)
                autoUndo = autoUndo.map { ($0.before.pinningMasks(before), $0.after.pinningMasks(before), $0.baseline?.pinningMasks(before)) }
                masksTask = Task { result }
                masks = .found(result)
                let moved = settings.unpinningMasks(Set(before.keys))
                loadedMaskVersions = moved.maskVersions
                loadedRemovals = nil
                inHand = (moved.maskVersions, nil)
                settings = moved
                // With removals: theirs, measured again from the regenerated photo's (unless
                // setting `moved` asked for them already).
                if settings.removalMasksKey != loadedRemovals { reloadMasks() }
                maskLog(String(format: "Edit %@: masks regenerated (%@) in %.2f s", name,
                               groups.map { $0.sorted().joined(separator: ", ") } ?? "all", Date().timeIntervalSince(t0)))
                pictureChanged()
                return result
            } catch {
                // The masks in use stay.
                masks = previous
                masksTask = previousTask
                say("Couldn't regenerate the masks: \(error.localizedDescription)", .error)
                log("Edit \(name): regenerating masks failed: \(error.localizedDescription)")
                return nil
            }
        }
    }

    /// Whether the item can be adjusted (`MaskItem.isAvailable`).
    func isAvailable(_ item: MaskItem) -> Bool { item.isAvailable(in: masks.masks) }

    /// What the Masks tool's + offers: the masks found in this photo. None until they're found.
    var addableRegions: [MaskRegion] { masks.masks?.addableRegions ?? [] }

    // MARK: Zoom

    private static let wholePicture = PhotoEngine.wholePicture
    /// The part of the picture on screen (normalized); the scopes measure only this.
    private var visible = EditorModel.wholePicture
    private var detailTask: Task<Void, Never>?
    private var detailGeneration = 0
    /// The detail render wanted now, readable from the render queue.
    private let latestDetail = LatestGeneration()

    func setVisibleRect(_ rect: CGRect) {
        guard rect != visible else { return }
        let edge = previewLongEdge
        visible = rect
        let isZoomed = rect.width < 0.95 || rect.height < 0.95
        if isZoomed != zoomed {
            zoomed = isZoomed
            RenderLog.write((isZoomed ? "zoomed in" : "zoomed out") + String(format: ": preview %.0f px, ", previewLongEdge) + memoryNote)
        }
        // Panning or zooming: the sharp area was made for the view that was, and its edges show
        // against the softer preview as the view moves. A new one comes when the view settles.
        dropDetail()
        // The picture is the same; the scopes measure the view. A zoom past where the preview's
        // size changes (`previewLongEdge`) renders at once; otherwise, with the scopes showing,
        // once the view is still a moment: rendering on every scroll (up to 120 a second) kept
        // the GPU busy all pan.
        scopeSettleTask?.cancel()
        if previewLongEdge != edge {
            requestRender()
        } else if measuresScopes {
            scopeSettleTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self, self.visible == rect else { return }
                self.requestRender()
            }
        }
        scheduleDetail()
    }

    /// A pan's or pinch's render (and scopes), once the view is still (`setVisibleRect`).
    private var scopeSettleTask: Task<Void, Never>?

    /// The sharp zoomed area is stale: gone at once, along with any render of it under way.
    private func dropDetail() {
        detailGeneration += 1
        latestDetail.set(detailGeneration)
        detailTask?.cancel()
        if detail != nil { detail = nil }
    }

    /// The picture's content changed: the sharp zoomed area is stale.
    private func pictureChanged() {
        if detail != nil { RenderLog.write("zoomed area cleared (picture changed)") }
        dropDetail()
        requestRender()
        // A tap (a stock, Auto, Undo): at once. Drags wait for the release (`setDragging`).
        scheduleDetail(settle: .zero)
        scheduleThumbnails()
    }

    /// Once zoom and pan have been still for `settle`, renders the visible area from the
    /// full-resolution RAW (`ZoomedRender`: only around that area, held for the next change).
    private func scheduleDetail(settle: Duration = .milliseconds(250)) {
        detailTask?.cancel()
        detailWaiting = false
        let wantsDetail = visible.width < 0.85 || visible.height < 0.85
        guard wantsDetail, showsEditAsSaved, let engine else { return }
        detailGeneration += 1
        latestDetail.set(detailGeneration)
        let generation = detailGeneration
        let region = visible, s = settings
        detailTask = Task { [weak self] in
            if settle > .zero { try? await Task.sleep(for: settle) }
            guard let self, !Task.isCancelled, !self.dragging, generation == self.detailGeneration else { return }
            let analysis = self.analysis, masks = self.masks.masks, zoom = self.scopeZoom, measure = self.measuresScopes
            let map = self.showsSharpeningMap
            // Measured by the preview's render, or by the masks being found: wait for them
            // rather than measure again on the queue every zoomed render shares (seconds).
            let masksFinding = if case .finding = self.masks { true } else { false }
            guard Self.analysisFits(analysis, s), !(masksFinding && s.needsMasks) else {
                self.detailWaiting = true
                return
            }
            let latest = self.latestDetail
            latest.set(generation)
            // One full-resolution decode at a time (they're large), skipping any that went stale
            // while waiting their turn.
            let rendered = await Background.editorRAW {
                let clock = ContinuousClock()
                var result: PhotoEngine.DetailResult?
                let took = clock.measure {
                    result = engine.renderDetail(settings: s, region: region, analysis: analysis, masks: masks, scopeZoom: zoom,
                                                 scopes: measure, sharpeningMap: map, isCurrent: { latest.get() == generation },
                                                 note: { RenderLog.write($0) })
                }
                // For the intermittent black frames (`RenderLog`): the sharp zoomed area, from the
                // full-resolution RAW, drawn over the preview.
                let ms = Double(took.components.seconds) * 1000 + Double(took.components.attoseconds) / 1e15
                RenderLog.render(String(format: "zoomed render %dx%d stock=%@ %.0f ms%@",
                                        result?.image.width ?? 0, result?.image.height ?? 0, s.stock, ms,
                                        result == nil ? " (skipped or failed)" : ""),
                                 image: result?.image)
                return result
            }
            guard !Task.isCancelled, generation == self.detailGeneration, let rendered else {
                RenderLog.write("zoomed render not shown (stale)")
                return
            }
            RenderLog.write("zoomed area shown")
            self.detail = (UIImage(cgImage: rendered.image), rendered.rect)
            // Scopes from the full-resolution pixels on screen, while the view stays put.
            if region == self.visible, zoom == self.scopeZoom, rendered.vectorTrace != nil || rendered.waveformTrace != nil {
                scopes.set(vector: rendered.vectorTrace, waveform: rendered.waveformTrace, histogram: rendered.histogram)
            }
        }
    }

    /// The zoomed render is waiting for the analysis or masks: the preview's next render
    /// (`renderLoop`) or the masks arriving (`masksFound`) schedule it again.
    private var detailWaiting = false
    /// A slider was let go: the sharp area is asked for once the exact picture is shown.
    private var detailAfterPicture = false

    /// The analysis does for `s`: measured from the same decode, or not needed.
    nonisolated private static func analysisFits(_ analysis: EditAnalysis?, _ s: EditSettings) -> Bool {
        analysis?.matches(s) ?? !EditAnalysis.isNeeded(for: s)
    }

    // MARK: Rendering

    private func requestRender() {
        guard phase == .ready, engine != nil else { return }
        renderLoop.setNeedsRender()
    }

    /// One render at a time, the newest state each time (`RenderLoop`).
    private lazy var renderLoop = RenderLoop<PhotoEngine.RenderResult?>(
        makeJob: { [weak self] in self?.renderJob() },
        deliver: { [weak self] result in self?.rendered(result) })

    /// The preview render for the editor as it is now.
    private func renderJob() -> RenderLoop<PhotoEngine.RenderResult?>.Job? {
        guard let engine else { return nil }
        // Before: Standard with no edits, in the current crop.
        var s = showingOriginal ? settings.before : settings
        if cropping { s.crop = .full }
        // Select on a Ranges page: only what the range takes, the rest grey (a mask's: inside
        // it); a range turned off too (the editor shows enabled ranges only), so Select still
        // dials it in.
        if showsRange, let id = selectedRange {
            let path = editStudio
            s[keyPath: path][range: id]?.isEnabled = true
            s[keyPath: path].showing = id
        }
        let allowDecode = !dragging
        // While a slider drags: the interactive shortcuts (and no decode); the exact picture
        // follows on release.
        let request = PhotoEngine.RenderRequest(
            settings: s, quality: allowDecode ? .exact : .interactive, allowDecode: allowDecode,
            masks: masks.masks, overlay: overlay, scopeRegion: cropping ? Self.wholePicture : visible,
            scopeZoom: scopeZoom, scopes: measuresScopes, sharpeningMap: showsSharpeningMap)
        let edge = previewLongEdge, dragFrames = self.dragFrames, drag = dragging
        return {
            engine.previewLongEdge = edge
            let clock = ContinuousClock()
            var result: PhotoEngine.RenderResult?
            let took = clock.measure { result = engine.render(request) }
            // For the intermittent black frames (`RenderLog`): measured off this queue.
            let ms = Double(took.components.seconds) * 1000 + Double(took.components.attoseconds) / 1e15
            if drag { dragFrames.withLock { $0.append(ms) } }
            RenderLog.render(String(format: "render %@ stock=%@ %.0f ms (%@) preview %.0f px footprint ", "\(request.quality)", s.stock, ms,
                                    result?.timing ?? "none", edge)
                                + MemoryMeter.mb(MemoryMeter.footprint()), image: result?.image)
            return result
        }
    }

    private func rendered(_ result: PhotoEngine.RenderResult?) {
        // The release's exact picture is shown (or failed): now the sharp area.
        if detailAfterPicture, !dragging, result == nil || result?.quality == .exact {
            detailAfterPicture = false
            scheduleDetail(settle: .zero)
        }
        guard let result else { return }
        // First paint done: with the Stock tool open, its thumbnails come next.
        if tool != .stock { primeReading() }
        analysis = result.analysis
        // Same picture (only the scopes moved, e.g. panning): keep the image view as is.
        if preview?.cgImage !== result.image { preview = UIImage(cgImage: result.image) }
        scopes.set(vector: result.vectorTrace, waveform: result.waveformTrace, histogram: result.histogram)
        // The zoomed render was waiting for this picture's measurements.
        if detailWaiting, Self.analysisFits(result.analysis, settings) {
            detailWaiting = false
            scheduleDetail()
        }
    }

    // MARK: Noise

    /// Starting noise reduction for this photo (nil: no controls, e.g. a DNG).
    var tunedNoise: EditSettings.Noise? { source?.tunedNoise }

    // MARK: Saving

    // MARK: Autosave (library photos)

    /// A library photo's recipe saves itself a moment after each change, and on close: there's
    /// no Save button (docs/LIBRARY-FORMAT-PLAN.md, "Editing, drafts and variants").
    /// A recipe from a newer version of Lightsmith: shown, never written.
    private(set) var readOnly = false
    private var loadingSettings = false
    private var autosaveTask: Task<Void, Never>?
    /// Fetching the original from Google Drive while opening (0…1); nil otherwise.
    @Published private(set) var downloadProgress: Double?
    /// The RAF's LibRaw backing is being made (`LibRawBacking.prepare`).
    @Published private(set) var makingBacking = false

    /// Makes `raw`'s LibRaw DNG (`LibRawBacking.prepare`) off the main thread, logging its time
    /// and memory. If it can't be made, the edit shows Core Image's decode with our noise
    /// reduction and sharpening.
    private func makeBacking(_ raw: URL) async {
        makingBacking = true
        defer { makingBacking = false }
        let meter = MemoryMeter.start()
        let made = await Background.editorRAW { () -> Result<String, Error> in
            Result { try LibRawBacking.prepare(raw).report }
        }
        let reading = meter.stop()
        RenderLog.write("libraw backing \(name): \(reading)")
        switch made {
        case .success(let report): log("\(report); \(reading)")
        case .failure(let error): log("LibRaw backing failed for \(name): \(error)")
        }
    }
    /// The variant being edited (resolved from the target when it named the main one).
    private var libraryVariant: UUID?
    private var unsaved = false

    /// The variant's name, shown with the photo's.
    @Published private(set) var variantName: String?

    /// The variant changed or was deleted on another device while open here, or a paste (a
    /// preset, Apply Auto) landed on it while it had changes not saved yet: the bar asks what to
    /// do, and autosave waits for the answer.
    enum Conflict: Equatable {
        case changed(device: String, theirs: EditSettings, theirsAuto: EditSettings?)
        case pasted(theirs: EditSettings, theirsAuto: EditSettings?)
        case deleted

        /// The other recipe, changed elsewhere or pasted.
        var theirs: (settings: EditSettings, auto: EditSettings?)? {
            switch self {
            case .changed(_, let theirs, let auto), .pasted(let theirs, let auto): return (theirs, auto)
            case .deleted: return nil
            }
        }
    }
    @Published private(set) var conflict: Conflict?
    private var remoteWatch: AnyCancellable?

    private func watchOtherDevices(key: String) {
        // Only syncs that touched this photo.
        remoteWatch = AppLibrary.shared.$remoteChanges
            .dropFirst()
            .filter { $0.keys.contains(key) }
            .sink { [weak self] changes in
                MainActor.assumeIsolated { self?.otherDevicesChanged(changes, key: key) }
            }
    }

    private func otherDevicesChanged(_ changes: AppLibrary.RemoteChanges, key: String) {
        guard !readOnly, conflict == nil, let id = libraryVariant else { return }
        Task {
            guard let library = AppLibrary.shared.library else { return }
            let variant = await library.variant(id, of: key)
            guard libraryVariant == id, conflict == nil else { return }
            if variant == nil || variant?.deleted == true {
                if await library.item(key) != nil { conflict = .deleted }
            } else if let variant, changes.variants.contains(VariantRef(key: key, id: id)),
                      variant.modified.device.id != library.device.id, variant.settings != settings {
                conflict = .changed(device: variant.modified.device.name, theirs: variant.settings, theirsAuto: variant.auto)
            }
            if conflict != nil { autosaveTask?.cancel() }
        }
    }

    /// Changed elsewhere, or pasted: show that recipe (yours is dropped).
    func loadTheirs() {
        guard let (theirs, theirsAuto) = conflict?.theirs else { return }
        // A tool on keeps their edit: its Cancel mustn't put back this one's part.
        finishTool(keep: true)
        conflict = nil
        unsaved = false
        opened = theirs
        openedAuto = theirsAuto
        // Loaded, not changed here: nothing to save.
        loadingSettings = true
        autoBaseline = theirsAuto
        settings = theirs
        loadingSettings = false
        syncAspect()
        if theirs.needsMasks { findMasks() }
        requestRender()
    }

    /// Changed elsewhere, or pasted: save yours as the newest, so it wins everywhere.
    func keepMine() {
        guard conflict?.theirs != nil else { return }
        conflict = nil
        unsaved = true
        Task { await writeVariant() }
    }

    /// Deleted elsewhere: keep this recipe as a new variant of the photo.
    func keepAsNewVariant() {
        let key = target.key
        guard conflict == .deleted else { return }
        conflict = nil
        Task {
            guard let library = AppLibrary.shared.library else { return }
            do {
                let name = await library.defaultVariantName(for: settings, of: key)
                let variant = try await library.createVariant(of: key, name: name, settings: settings, auto: autoBaseline)
                libraryVariant = variant.id
                variantName = variant.name
                unsaved = false
                AppLibrary.shared.changed()
            } catch {
                say("Couldn't keep it: \(error.localizedDescription)", .error)
            }
        }
    }

    // MARK: Copy and paste (docs/PRESETS-PLAN.md, B7)

    /// The variant open, for copy and paste (`PasteEditor`); nil until it's open.
    var photo: VariantRef? {
        libraryVariant.map { VariantRef(key: target.key, id: $0) }
    }

    /// The photo open, when the Library's copy, paste and presets can work on it: a library
    /// variant this editor can change.
    var libraryPhoto: VariantRef? { readOnly ? nil : photo }

    /// Saves what hasn't been saved yet: before a paste or its undo reads the variant.
    func saveNow() async {
        guard unsaved else { return }
        autosaveTask?.cancel()
        await writeVariant()
    }

    /// The edit as it is now, as copied: with its Auto baseline, its as-shot white balance and
    /// size. Nil until the photo has opened.
    func copiedEdit(camera: String?) -> CopiedEdit? {
        guard phase == .ready, let source else { return nil }
        return CopiedEdit(settings: settings, auto: autoBaseline, source: source, camera: camera)
    }

    /// A paste, a preset, Auto or their undo wrote this recipe to the variant open: shown, not
    /// written again. Undo Changes still goes back to the edit as opened; the banner's Undo takes
    /// the paste back.
    func takeFromLibrary(settings new: EditSettings, auto: EditSettings?) {
        guard phase == .ready, !readOnly, new != settings || auto != autoBaseline else { return }
        autosaveTask?.cancel()
        // Changed here since the paste read it (it saved first): ask, rather than drop that.
        if unsaved {
            conflict = .pasted(theirs: new, theirsAuto: auto)
            return
        }
        unsaved = false
        loadingSettings = true
        autoBaseline = auto
        settings = new
        loadingSettings = false
        syncAspect()
        if new.needsMasks { findMasks() }
        requestRender()
    }

    /// Duplicate as variant: saves this one, then carries on editing a copy of it.
    func duplicateAsVariant() {
        let key = target.key
        guard !readOnly, conflict == nil, let id = libraryVariant else { return }
        autosaveTask?.cancel()
        Task {
            guard let library = AppLibrary.shared.library else { return }
            guard await writeVariant() else { return }
            if let picture = await pictureAsSaved() {
                await storePreview(picture, of: id, key: key, library: library)
            }
            do {
                let copy = try await library.duplicateVariant(id, of: key)
                libraryVariant = copy.id
                variantName = copy.name
                AppLibrary.shared.changed()
                say("Now editing “\(copy.name)”")
            } catch {
                say("Couldn't duplicate: \(error.localizedDescription)", .error)
            }
        }
    }

    /// The edit as saved, for the variant's preview: its recipe now, at exact quality, cropped,
    /// with no mask tint. Usually the picture on screen, from the engine's last pictures; otherwise
    /// (closed in Crop, holding Before, a tint, a render not finished) rendered now.
    private func pictureAsSaved() async -> (image: CGImage, settings: EditSettings)? {
        guard let engine else { return nil }
        let s = settings, masks = self.masks.masks
        let result = await Background.editor {
            engine.render(PhotoEngine.RenderRequest(settings: s, masks: masks, scopes: false))
        }
        return result.map { ($0.image, s) }
    }

    /// True if stored: not if it couldn't be encoded or written, or the variant has changed
    /// since `picture` (a newer edit's preview is never replaced). `flush` false: the store gets
    /// it with the next `flushOutbox`.
    @discardableResult
    private func storePreview(_ picture: (image: CGImage, settings: EditSettings), of id: UUID, key: String,
                              library: LightsmithLibrary, flush: Bool = true) async -> Bool {
        let image = picture.image
        // At most the library's preview size, as the Mac stores it: zoomed in, the picture is
        // the larger zoomed preview's (`zoomedPreview`).
        let data = await Background.editor { () -> Data? in
            ImageLoading.thumbnail(of: image, maxPixelSize: LibraryKeeping.previewPixels).flatMap(LibraryKeeping.heic)
        }
        guard let data else { return false }
        let stored = try? await library.storePreview(data, for: VariantRef(key: key, id: id), version: LibraryCoding.hash(picture.settings),
                                                     flush: flush, onlyIfCurrent: true)
        return stored ?? false
    }

    /// The picture on screen is the edit as saved: not the uncropped Crop view, Before, a mask
    /// tint or a colour range shown alone. Only then is the sharp zoomed area drawn over it.
    var showsEditAsSaved: Bool { !cropping && !showingOriginal && overlay == nil && !showsRange }

    private func scheduleAutosave() {
        guard !readOnly, !loadingSettings, phase == .ready, conflict == nil else { return }
        unsaved = true
        autosaveTask?.cancel()
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            // Mid-drag (a slider, a handle, a brush stroke): saved when it ends (`setDragging`).
            guard !Task.isCancelled, self?.dragging == false else { return }
            await self?.writeVariant()
        }
    }

    /// `flush` false: written on this iPhone, and sent to the store later (`flushOutbox`).
    /// False if it couldn't be written (the edit is still unsaved).
    @discardableResult
    private func writeVariant(flush: Bool = true) async -> Bool {
        // A stroke under way (leaving mid-stroke) ends first: its pixels become a file.
        endStroke()
        guard unsaved else { return true }
        let key = target.key
        guard conflict == nil, let id = libraryVariant,
              let library = AppLibrary.shared.library else { return false }
        unsaved = false
        // Its brushes' files first.
        await drawnSaving?.value
        do {
            try await library.updateVariant(id, of: key, settings: settings, auto: .some(autoBaseline), flush: flush)
            return true
        } catch {
            unsaved = true
            say("Couldn't save the edit: \(error.localizedDescription)", .error)
            return false
        }
    }

    /// Until `finish`: the library holds its background work back (`AppLibrary.editorOpened`).
    private var holdingLibrary = true

    private func releaseLibrary() {
        guard holdingLibrary else { return }
        holdingLibrary = false
        AppLibrary.shared.editorClosed()
    }

    /// Closing: saves any change still waiting, and stores the edit as saved (`pictureAsSaved`)
    /// as the variant's preview. Then the library's background work carries on.
    ///
    /// The Library shows the edit at once: the recipe is written on this iPhone first (Google
    /// Drive gets it afterwards, with the preview), and the editor's picture stands in for
    /// the preview until its file is written (`LibraryImageLoader.showJustEdited`). No other
    /// previews render until it is (`AppLibrary.catchUpPreviews`).
    func finish() async {
        // A fill still under way is dropped: it would hold the photo's decode, and its removal
        // isn't in the edit being written.
        fills.reset()
        showSharpening = false
        defer {
            releaseLibrary()
            AppLibrary.shared.catchUpPreviews()
        }
        autosaveTask?.cancel()
        let key = target.key
        guard !readOnly, let id = libraryVariant,
              let library = AppLibrary.shared.library else { return }
        remoteWatch = nil
        // Closed with the bar still up: nothing is written (the other device's edit stands).
        guard conflict == nil else { return }
        guard unsaved || hasChanges else { return }
        // Not saved: it says so, and the Library keeps showing the edit as it was.
        guard await writeVariant(flush: false) else { return }
        guard let picture = await pictureAsSaved(), let variant = await library.variant(id, of: key),
              variant.settings == picture.settings else {
            AppLibrary.shared.changed()
            Task { await library.flushOutbox() }
            return
        }
        LibraryImageLoader.showJustEdited(picture.image, for: variant)
        AppLibrary.shared.changed()
        AppLibrary.shared.storingPreview()
        releaseLibrary()
        // Not stored (it couldn't be encoded or written, or the variant changed since): the
        // picture goes on standing in until a newer preview is, or memory runs short.
        if await storePreview(picture, of: id, key: key, library: library, flush: false) {
            LibraryImageLoader.dropJustEdited(variant)
            AppLibrary.shared.changed()   // its file is a new version
        }
        AppLibrary.shared.previewStored()
        // Without this model: it's freed while the network takes its time.
        Task { await library.flushOutbox() }
    }
}

/// What the editor opens: one variant of a Lightsmith Library photo.
struct EditTarget: Hashable {
    let key: String
    /// Nil: the photo's main variant.
    let variant: UUID?
}

enum EditorError: LocalizedError {
    case notInLibrary, originalMissing
    var errorDescription: String? {
        switch self {
        case .notInLibrary: return "This photo isn't in the Lightsmith Library any more."
        case .originalMissing: return "Its original isn't on this iPhone."
        }
    }
}

extension EditorModel: MaskPartEditing {}

extension EditorModel: PasteEditor {}
