import CoreGraphics
import Foundation
import LightsmithKit

/// The tools Claude can call on the editor (docs/CLAUDE-MCP-PLAN.md): what's open, its sliders,
/// the picture at a size Claude picks (all of it or a part), the histogram as numbers, a preview
/// of slider changes that leaves the edit as it is, and a proposal the owner applies or dismisses
/// in the editor. None of them changes the edit itself. They read the photo open in the editor as it is at the call, and
/// render from its engine, so Claude sees what the owner sees.
enum ClaudeTools {
    static let instructions = """
        Lightsmith is a photo editor with film-stock rendering. These tools read the photo open in its editor. \
        Start with get_photo. Look with render: about 1024 px for the whole picture (larger is scaled down by the \
        model anyway, and costs more), and a region at 512-768 px to judge detail such as a face, skin, grain or \
        sharpness. Use get_scopes for exposure and clipping: its numbers are cheaper and more exact than judging \
        a picture. list_controls gives each slider's value, range, and what it does. preview_changes renders the \
        photo with slider values you choose, to check an idea before suggesting it, without changing the edit. \
        When you have changes to suggest, send them with propose_plan: Lightsmith shows them on the photo, \
        listed over its panel, and the owner applies them all or dismisses them. Nothing changes the edit \
        until they apply it; get_photo says what became of your last proposal. \
        The owner may have Lightsmith ask them before Claude sees each photo: if a tool says it is waiting \
        for them, ask them in the conversation to answer in Lightsmith, then try again; if they didn't allow \
        it, don't ask again unless they say so.
        """

    /// Reads the photo open, once `ClaudeAccess` allows it. Its argument is what the tool reads,
    /// in the owner's words, for the question, the badge and the log.
    typealias Snapshot = @Sendable (_ what: String) async throws -> MacEditorModel.ToolSnapshot

    @MainActor
    static func all(editor: MacEditorModel, access: ClaudeAccess) -> [MCPTool] {
        let snapshot: Snapshot = { what in
            guard let s = await MainActor.run(body: { editor.toolSnapshot }) else {
                throw MCPToolError("No photo is open in Lightsmith's editor (or it's still loading). Ask the owner to open one.")
            }
            switch await access.permit(key: s.key, photo: s.name, what: what) {
            case .allowed:
                return s
            case .refused:
                throw MCPToolError("The owner hasn't let Claude see this photo. Don't ask for it again unless they say they've allowed it in Lightsmith.")
            case .unanswered:
                throw MCPToolError("Lightsmith is asking the owner whether Claude may see this photo, and they haven't answered yet. Ask them to click Allow over the photo in Lightsmith, then try again.")
            case .moved:
                throw MCPToolError("The editor went to another photo before the owner answered. Ask them which photo to look at.")
            }
        }
        return [getPhoto(snapshot), listControls(snapshot), render(snapshot), scopes(snapshot), previewChanges(snapshot),
                proposePlan(snapshot, editor: editor)]
    }

    /// A region in the owner's words: how much of the picture, and roughly where.
    static func describe(_ region: CGRect?) -> String {
        guard let r = region else { return "Whole picture" }
        return String(format: "Close-up, %.0f%% × %.0f%% of the picture", r.width * 100, r.height * 100)
    }

    // MARK: get_photo

    static func getPhoto(_ snapshot: @escaping Snapshot) -> MCPTool {
        MCPTool(name: "get_photo", title: "Photo open in the editor",
                description: "The photo open in Lightsmith's editor: its name, finished size in pixels, film stock, white balance, which sliders are moved from where this photo starts, and whether it has masks or people.",
                readOnly: true) { _ in
            let s = try await snapshot("Name, size, film stock and moved sliders")
            let e = s.settings, source = s.engine.source
            let size = e.finishedSize(of: source.size)
            var o: [String: JSONValue] = [
                "name": .string(s.name),
                "finishedSize": ["width": .int(Int(size.width)), "height": .int(Int(size.height))],
                "stock": .string(StockChoice(e).name ?? e.stock),
                "whiteBalance": [
                    "kelvin": .int(Int(e.temperature ?? source.asShotTemperature)),
                    // As the Tint control takes it (−1…1 from as shot).
                    "tint": .rounded(source.tintSlider(e.tint ?? source.asShotTint)),
                    "asShot": .bool(e.temperature == nil && e.tint == nil),
                ],
                "cropped": .bool(!e.crop.isFull),
                "masks": .int(e.activeLayers.count),
                "hasPeople": .bool(s.hasPeople),
                "changedControls": EditControls.describe(e, start: s.start, source: source, changedOnly: true),
            ]
            if let v = s.variantName { o["variant"] = .string(v) }
            if s.readOnly { o["readOnly"] = "Made by a newer Lightsmith: shown, never written" }
            if s.masksFinding { o["note"] = "Masks are still being found: renders show the edit without them for now" }
            if let p = s.proposal { o["lastProposal"] = .string(p.rawValue) }
            return .json(.object(o))
        }
    }

    // MARK: list_controls

    static func listControls(_ snapshot: @escaping Snapshot) -> MCPTool {
        MCPTool(name: "list_controls", title: "Editor sliders",
                description: "The editor's whole-frame sliders: name, section, current value, start (where Reset puts it on this photo), min, max, unit and what it does. Masks, colour ranges, curves and per-person Portrait values aren't included.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "section": ["type": "string", "enum": .array(EditControls.sections.map { .string($0) }),
                                    "description": "Only this section's sliders"],
                        "changed_only": ["type": "boolean", "description": "Only sliders moved from their start"],
                    ],
                ],
                readOnly: true) { args in
            let s = try await snapshot("Slider values")
            return .json(EditControls.describe(s.settings, start: s.start, source: s.engine.source, section: args["section"]?.string,
                                               changedOnly: args["changed_only"]?.bool ?? false))
        }
    }

    // MARK: render

    static let regionSchema: JSONValue = [
        "type": "object",
        "description": "A part of the finished picture, each value 0-1 with the origin at the top left (x 0.5, width 0.5 is the right half). Omit for the whole picture.",
        "properties": ["x": ["type": "number"], "y": ["type": "number"], "width": ["type": "number"], "height": ["type": "number"]],
        "required": ["x", "y", "width", "height"],
    ]

    static let longEdges = 128...2048
    static let longEdgeSchema: JSONValue = [
        "type": "integer", "minimum": .int(longEdges.lowerBound), "maximum": .int(longEdges.upperBound), "default": 1024,
        "description": "The picture's long side in pixels",
    ]

    static func parseLongEdge(_ args: JSONValue) -> Int {
        Int((args["long_edge"]?.double ?? 1024).clamped(to: Double(longEdges.lowerBound)...Double(longEdges.upperBound)))
    }

    static func render(_ snapshot: @escaping Snapshot) -> MCPTool {
        MCPTool(name: "render", title: "Render the picture",
                description: "The photo as edited (or as before any edit) as a JPEG, fitted to long_edge pixels. Give a region to see part of it at higher detail; the region is rendered from the full-resolution RAW.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "long_edge": longEdgeSchema,
                        "region": regionSchema,
                        "before": ["type": "boolean", "default": false, "description": "The photo before any edit, for comparison"],
                    ],
                ],
                readOnly: true) { args in
            let longEdge = parseLongEdge(args)
            let region = try parseRegion(args["region"])
            let before = args["before"]?.bool == true
            let s = try await snapshot("\(describe(region)), \(longEdge) px\(before ? ", before the edit" : "")")
            let (jpeg, _) = try await encodedPicture(s, settings: before ? s.settings.before : s.settings, region: region,
                                           longEdge: longEdge, scopes: false, what: "render")
            let what = region.map { String(format: "region x %.2f y %.2f w %.2f h %.2f", $0.minX, $0.minY, $0.width, $0.height) }
                ?? "whole picture"
            return MCPToolResult([.image(jpeg.data, mimeType: "image/jpeg"),
                                  .text("\(s.name): \(what), \(jpeg.width)×\(jpeg.height) px\(before ? ", before" : "")")])
        }
    }

    // MARK: preview_changes

    static func previewChanges(_ snapshot: @escaping Snapshot) -> MCPTool {
        MCPTool(name: "preview_changes", title: "Preview slider changes",
                description: "The photo as it would look with some sliders moved, as a JPEG like render's, without changing the edit: the owner's photo stays as it is. Each change is a slider name from list_controls and the value to set it to (not an amount to add); a value outside the slider's range is kept to it. Sliders not named keep their values. Set scopes to also get the histogram numbers of the result, as get_scopes gives them.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "changes": changesSchema,
                        "long_edge": longEdgeSchema,
                        "region": regionSchema,
                        "scopes": ["type": "boolean", "default": false, "description": "Also the result's histogram numbers"],
                    ],
                    "required": ["changes"],
                ],
                readOnly: true) { args in
            let asked = try parseChanges(args)
            let longEdge = parseLongEdge(args)
            let region = try parseRegion(args["region"])
            let withScopes = args["scopes"]?.bool == true
            let s = try await snapshot("Preview with \(sliders(asked.count)) moved, \(describe(region).lowercased()), \(longEdge) px")
            let (settings, changes) = EditControls.apply(controls(asked, s), to: s.settings)
            let (jpeg, histogram) = try await encodedPicture(s, settings: settings, region: region, longEdge: longEdge,
                                                   scopes: withScopes, what: "preview")
            var content: [MCPToolResult.Content] = [
                .image(jpeg.data, mimeType: "image/jpeg"),
                .text("Preview of \(s.name), not applied: \(moved(changes)). \(jpeg.width)×\(jpeg.height) px."),
            ]
            if let histogram {
                content.append(.text(HistogramSummary.describe(histogram).jsonString))
            }
            return MCPToolResult(content)
        }
    }

    static let changesSchema: JSONValue = [
        "type": "array", "minItems": 1,
        "items": [
            "type": "object",
            "properties": ["name": ["type": "string", "description": "A slider's name from list_controls"],
                           "value": ["type": "number", "description": "The value to set it to"]],
            "required": ["name", "value"],
        ],
    ]

    /// `changes` as names and values, each slider once. Unknown names are refused here, before
    /// the owner is asked: a mistake shouldn't put a question over their photo. The controls come
    /// once the photo is read (`controls`): White Balance's need its as-shot values.
    static func parseChanges(_ args: JSONValue) throws -> [(name: String, value: Double)] {
        guard case .array(let items)? = args["changes"], !items.isEmpty else {
            throw MCPToolError("changes needs at least one {name, value}")
        }
        let asked = try items.map { item -> (name: String, value: Double) in
            guard let name = item["name"]?.string, let value = item["value"]?.double else {
                throw MCPToolError("Each change needs a name (from list_controls) and a number value")
            }
            return (name, value)
        }
        let unknown = asked.map(\.name).filter { !EditControls.names.contains($0.lowercased()) }
        guard unknown.isEmpty else {
            throw MCPToolError("Not a slider: \(unknown.joined(separator: ", ")). Use names from list_controls.")
        }
        // A slider named twice: its last value, once (where it was first named).
        var last: [String: Double] = [:]
        for c in asked { last[c.name.lowercased()] = c.value }
        var seen = Set<String>()
        return asked.compactMap { c in
            seen.insert(c.name.lowercased()).inserted ? (c.name, last[c.name.lowercased()] ?? c.value) : nil
        }
    }

    /// `asked`'s controls on the photo `s` is of.
    static func controls(_ asked: [(name: String, value: Double)], _ s: MacEditorModel.ToolSnapshot)
        -> [(control: EditControl, value: Double)] {
        EditControls.resolve(asked, source: s.engine.source).changes
    }

    // MARK: propose_plan

    static func proposePlan(_ snapshot: @escaping Snapshot, editor: MacEditorModel) -> MCPTool {
        MCPTool(name: "propose_plan", title: "Propose slider changes",
                description: "Shows a set of slider changes to the owner in Lightsmith: the photo shows them, marked as your proposal, and the panel lists each slider's from → to under your reason. The owner applies all of them (one step they can undo) or dismisses them; nothing changes until they apply. A new proposal replaces an open one. This returns once it's shown: get_photo's lastProposal says later whether it's open, applied, dismissed or closed (they went to another photo). Changes are as preview_changes takes them: slider names from list_controls and the values to set.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "changes": changesSchema,
                        "reason": ["type": "string", "description": "Why, in a sentence or two the owner reads over the changes"],
                    ],
                    "required": ["changes", "reason"],
                ],
                readOnly: false) { args in
            let asked = try parseChanges(args)
            let reason = args["reason"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let s = try await snapshot("Proposal with \(sliders(asked.count)) to change")
            let changes = controls(asked, s)
            let listed = try await MainActor.run {
                try editor.propose(key: s.key, reason: reason, changes: changes)
                return EditControls.apply(changes, to: editor.settings).changes
            }
            return MCPToolResult([.text("Shown to the owner on \(s.name), not applied: \(moved(listed)). They apply it all or dismiss it; get_photo's lastProposal says which.")])
        }
    }

    /// "1 slider", "3 sliders".
    static func sliders(_ n: Int) -> String { n == 1 ? "1 slider" : "\(n) sliders" }

    /// Each change as Claude reads it back: "Exposure 0 → 0.3", and what was asked when it was
    /// kept to the slider's range.
    static func moved(_ changes: [EditControls.Change]) -> String {
        changes.map { c in
            "\(c.name) \(number(c.from)) → \(number(c.to))" + (c.clamped ? " (asked \(number(c.asked)), kept to its range)" : "")
        }.joined(separator: "; ")
    }

    /// A slider value, here and in the proposal's panel: at most two decimals, no trailing zeros,
    /// always with a point (what Claude reads and what the owner sees match).
    static func number(_ v: Double) -> String {
        String(format: "%.2f", abs(v) < 0.005 ? 0 : v).replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
    }

    // MARK: get_scopes

    static func scopes(_ snapshot: @escaping Snapshot) -> MCPTool {
        MCPTool(name: "get_scopes", title: "Histogram as numbers",
                description: "The edited picture's histogram as numbers: per channel (luma, red, green, blue) the mean, percentiles and the percentage clipped to black and to white, on the 0-255 sRGB scale; and luma in 16 bins. Give a region to measure only that part (a face, the sky).",
                inputSchema: ["type": "object", "properties": ["region": regionSchema]],
                readOnly: true) { args in
            let region = try parseRegion(args["region"])
            let s = try await snapshot(region == nil ? "Histogram" : "Histogram of a part of the picture")
            guard let histogram = await picture(s, settings: s.settings, region: region, longEdge: 768, scopes: true)?.histogram else {
                throw MCPToolError("The measure didn't finish: the editor may have moved to another photo. Try again.")
            }
            return .json(HistogramSummary.describe(histogram))
        }
    }

    // MARK: Rendering

    /// `picture` as a JPEG fitted to `longEdge`, with its histogram if `scopes`; `what` names it
    /// in the error when it doesn't finish.
    static func encodedPicture(_ s: MacEditorModel.ToolSnapshot, settings: EditSettings, region: CGRect?, longEdge: Int, scopes: Bool,
                     what: String) async throws -> (jpeg: (data: Data, width: Int, height: Int), histogram: Scopes.Histogram?) {
        guard let rendered = await picture(s, settings: settings, region: region, longEdge: longEdge, scopes: scopes),
              let jpeg = MCPImages.jpeg(rendered.image, longEdge: longEdge) else {
            throw MCPToolError("The \(what) didn't finish: the editor may have moved to another photo. Try again.")
        }
        return (jpeg, rendered.histogram)
    }

    /// `settings` on the photo, all of it or `region`, at about `longEdge`: a whole picture no
    /// larger than the preview from the preview decode (no file read, nothing the editor holds
    /// is moved); anything else from the full RAW, as the zoomed view is.
    static func picture(_ s: MacEditorModel.ToolSnapshot, settings: EditSettings, region: CGRect?, longEdge: Int,
                        scopes: Bool) async -> (image: CGImage, histogram: Scopes.Histogram?)? {
        // The editor's own preview of this edit, when it's big enough (and measured, for scopes):
        // nothing rendered, and the owner's next render doesn't wait behind Claude's.
        if region == nil, settings == s.settings, let shown = s.shown,
           max(shown.image.width, shown.image.height) >= longEdge, !scopes || shown.histogram != nil {
            return shown
        }
        let engine = s.engine, masks = s.masks
        if region == nil, Double(longEdge) <= s.previewLongEdge {
            return await Background.editor {
                engine.render(PhotoEngine.RenderRequest(settings: settings, masks: masks, scopes: scopes, interactive: false)).map { ($0.image, $0.histogram) }
            }
        }
        let analysis = s.analysis
        return await Background.editorRAW {
            engine.renderDetail(settings: settings, region: region ?? PhotoEngine.wholePicture, longEdge: Double(longEdge),
                                analysis: engine.analysis(for: settings) ?? analysis, masks: masks, scopes: scopes)
                .map { ($0.image, $0.histogram) }
        }
    }

    static func parseRegion(_ value: JSONValue?) throws -> CGRect? {
        guard let value, value != .null else { return nil }
        guard let x = value["x"]?.double, let y = value["y"]?.double, let w = value["width"]?.double, let h = value["height"]?.double
        else { throw MCPToolError("region needs x, y, width and height, each 0-1") }
        let r = CGRect(x: x, y: y, width: w, height: h).intersection(PhotoEngine.wholePicture)
        guard !r.isNull, r.width >= 0.01, r.height >= 0.01 else {
            throw MCPToolError("region must lie within 0-1 and be at least 0.01 wide and high")
        }
        return r
    }
}
