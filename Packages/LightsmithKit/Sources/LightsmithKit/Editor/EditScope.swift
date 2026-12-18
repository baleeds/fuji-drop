import Foundation

// One rule for what's changed (docs/EDIT-RULES-PLAN.md): a scope is what one Reset covers, and
// it's adjusted when that Reset would change the edit. Every dot and every Reset in both editors
// comes from here, so a dot and its Reset can't disagree.

/// The editors' tools, in the tool row's order (both apps; the Mac's ⌘1… follow it), Light (with
/// white balance) first: where an edit opens. Crop and Remove are tool modes (docs/PORTRAIT-PLAN.md
/// › Crop and Remove as tool modes), not tabs: the Mac's toolbar starts them, the iPhone's Tools.
public enum EditTool: String, CaseIterable, Identifiable, Sendable {
    case light = "Light", color = "Color", portrait = "Portrait", masks = "Masks", stock = "Stock", detail = "Detail"
    case crop = "Crop", remove = "Remove"
    public var id: String { rawValue }

    /// The tool an editor opens on: the row's first.
    public static let opening = EditTool.light

    /// Changes what's in the frame, not how it looks (docs/REMOVE-PLAN.md): a tool mode, not a tab.
    public var changesFrame: Bool { self == .crop || self == .remove }

    /// The tabs (both apps): all but Crop and Remove (Portrait only when the photo has people).
    public static let panels = allCases.filter { !$0.changesFrame }
    /// The tool modes: the Mac's toolbar buttons, the iPhone's Tools sheet.
    public static let modes = allCases.filter(\.changesFrame)

    /// The edit values this tool sets (what copy and paste move). Portrait's (the person and skin
    /// layers, Face Enhance, people's own values) are part of the masks'.
    public var part: EditSettings.Part {
        switch self {
        case .portrait, .masks: return .masks
        case .stock: return .stock
        case .light: return .light
        case .color: return .color
        case .detail: return .detail
        case .crop: return .geometry
        case .remove: return .removals
        }
    }
}

/// Color's pages, the same on both apps (owner, Dec 18): its sliders, the colour editor's ranges,
/// and the wheels.
public enum ColorPage: String, CaseIterable, Identifiable, Sendable {
    case basic = "Basic", editor = "Editor", balance = "Balance"
    public var id: String { rawValue }
}

/// A mask's Color Tools' pages (docs/PORTRAIT-PLAN.md): its colour editor's ranges, and its four
/// wheels (Offset, Shadows, Midtones, Highlights).
public enum MaskColorPage: String, CaseIterable, Identifiable, Sendable {
    case ranges = "Ranges", wheels = "Wheels"
    public var id: String { rawValue }
}

/// What one Reset covers, and so what one dot means.
public enum EditScope: Hashable, Sendable {
    /// A tool: its part of the edit as a new edit has it. Masks: its listed masks (not
    /// Portrait's); Portrait: `portrait(person: nil)`.
    case tool(EditTool)
    /// One of Color's pages.
    case color(ColorPage)
    /// The mask item holding the layer with this id (People: with Face Enhance and everyone's
    /// own values).
    case mask(UUID)
    /// Some sliders of the layer with this id (a mask's section).
    case maskSliders(UUID, [MaskSlider])
    /// A Color Tools page of the layer with this id; nil: both (the section).
    case maskColor(UUID, MaskColorPage?)
    /// Portrait: nil, All's values, Face Enhance and everyone's own; a person, their own values.
    case portrait(person: FaceKey?)
    /// Portrait's Person or Skin under All: the whole layer (its sliders, and any value from older
    /// edits, People's Lens Blur).
    case portraitLayer(MaskRegion)
    /// Some Portrait sliders: All's values (nil), or a person's own (a section, one slider).
    case portraitControls([PortraitControl], person: FaceKey?)
}

extension EditSettings {
    /// The edit with `scope` reset: as a new edit (`fresh`) has it, the rest left as it is.
    public func resetting(_ scope: EditScope, fresh: EditSettings) -> EditSettings {
        var s = self
        s.reset(scope, fresh: fresh)
        return s
    }

    /// Whether `scope` is changed: its Reset would change the edit (its dot). Exact: a value a
    /// hair off its reset counts.
    public func isAdjusted(_ scope: EditScope, fresh: EditSettings) -> Bool {
        resetting(scope, fresh: fresh) != self
    }

    /// Resets `scope`: as a new edit (`fresh`) has it.
    public mutating func reset(_ scope: EditScope, fresh: EditSettings) {
        switch scope {
        case .tool(.masks):
            for item in listedMaskItems { resetMaskItem(item) }
        case .tool(.portrait):
            resetPortrait()
        case .tool(let tool):
            copy(tool.part, from: fresh)
        case .color(.basic):
            // The whole part, then the other pages put back (the editor's density is Basic's).
            var (grading, studio) = (colorGrading, colorStudio)
            studio.density = fresh.colorStudio.density
            copy(.color, from: fresh)
            (colorGrading, colorStudio) = (grading, studio)
        case .color(.editor):
            colorStudio.ranges = fresh.colorStudio.ranges
        case .color(.balance):
            colorGrading = fresh.colorGrading
            colorStudio.master = fresh.colorStudio.master
        case .mask(let id):
            if let item = maskItems.first(where: { $0.layers.contains { $0.id == id } }) { resetMaskItem(item) }
        case let .maskSliders(id, sliders):
            for slider in sliders { self[layer: id][keyPath: slider.keyPath] = 0 }
        case let .maskColor(id, page):
            var a = self[layer: id]
            if page != .wheels { a.colorStudio.ranges = [] }
            if page != .ranges {
                a.colorGrading = ColorGrading()
                a.colorStudio.master = ColorGrading.Wheel()
            }
            self[layer: id] = a
        case .portrait(let person):
            if let person { resetPortrait(person: person) } else { resetPortrait() }
        case .portraitLayer(let region):
            self[region] = MaskAdjustments()
        case let .portraitControls(controls, person):
            for control in controls {
                if let person { clearOverride(control, person: person) } else { setValue(control, 0) }
            }
        }
    }
}

/// The scopes changed in an edit, found once per change (not on every redraw): what the
/// editors' tabs and pages show their dots from.
public struct EditChanges: Equatable, Sendable {
    private var adjusted: Set<EditScope> = []

    public init() {}

    public init(_ s: EditSettings, fresh: EditSettings, scopes: some Sequence<EditScope>) {
        adjusted = Set(scopes.filter { s.isAdjusted($0, fresh: fresh) })
    }

    public func contains(_ scope: EditScope) -> Bool { adjusted.contains(scope) }
}
