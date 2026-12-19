import CoreGraphics
import Foundation
import LightsmithKit

/// The tools Claude can call on the editor (docs/CLAUDE-MCP-PLAN.md, docs/CLAUDE-TOOLS-PLAN.md):
/// what's open, its sliders, its masks and people,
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
        a picture. list_controls gives each slider's value, range, and what it does. list_masks gives the edit's \
        masks and the regions found in the photo (sky, subject, people…); a change with mask set adjusts one \
        (naming a found region adds its mask). Masks are only adjusted: never drawn, reshaped or inverted. \
        list_people gives the people Portrait can adjust one by one, by number; render with label_people draws \
        each number beside its face, so you can tell who is who. Each person's Portrait sliders follow All's \
        (person "all") unless that person has their own value; a value set equal to All's follows All again. \
        preview_changes renders the photo with values you choose, to check an idea before suggesting it, without \
        changing the edit. When you have changes to suggest, send them with propose_plan: Lightsmith shows them \
        on the photo, listed over its panel by section, mask and person; the owner can leave any of those out, \
        then applies the rest or dismisses them. Nothing changes the edit until they apply it; get_photo says \
        what became of your last proposal, and what was left out. \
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
        return [getPhoto(snapshot), listControls(snapshot), listMasks(snapshot), listPeople(snapshot), render(snapshot),
                scopes(snapshot), previewChanges(snapshot), proposePlan(snapshot, editor: editor)]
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
                    "kelvin": .int(Int(source.temperature(of: e))),
                    // As the Tint control takes it (−1…1 from as shot).
                    "tint": .rounded(source.tintSlider(source.tint(of: e))),
                    "asShot": .bool(e.temperature == nil && e.tint == nil),
                ],
                "cropped": .bool(!e.crop.isFull),
                "masks": .int(e.layers.count),
                "hasPeople": .bool(s.hasPeople),
                "people": .int(s.faces.count),
                "changedControls": EditControls.describe(e, start: s.start, source: source, changedOnly: true),
            ]
            if let v = s.variantName { o["variant"] = .string(v) }
            if s.readOnly { o["readOnly"] = "Made by a newer Lightsmith: shown, never written" }
            if s.masksFinding { o["note"] = "Masks are still being found: renders show the edit without them for now" }
            if let p = s.proposal {
                o["lastProposal"] = .string(p.name)
                if case .partlyApplied(let leftOut) = p { o["lastProposalLeftOut"] = .array(leftOut.map { .string($0) }) }
            }
            return .json(.object(o))
        }
    }

    // MARK: list_controls

    static func listControls(_ snapshot: @escaping Snapshot) -> MCPTool {
        MCPTool(name: "list_controls", title: "Editor sliders",
                description: "The editor's whole-frame sliders: name, section, current value, start (where Reset puts it on this photo), min, max, unit and what it does. Masks' sliders are in list_masks, people's in list_people; colour ranges and curves aren't included.",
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
                        "label_people": labelPeopleSchema,
                    ],
                ],
                readOnly: true) { args in
            let longEdge = parseLongEdge(args)
            let region = try parseRegion(args["region"])
            let before = args["before"]?.bool == true
            let s = try await snapshot("\(describe(region)), \(longEdge) px\(before ? ", before the edit" : "")")
            let (jpeg, _) = try await encodedPicture(s, settings: before ? s.settings.before : s.settings, region: region,
                                           longEdge: longEdge, scopes: false, labels: labels(s, args), what: "render")
            let what = region.map { String(format: "region x %.2f y %.2f w %.2f h %.2f", $0.minX, $0.minY, $0.width, $0.height) }
                ?? "whole picture"
            return MCPToolResult([.image(jpeg.data, mimeType: "image/jpeg"),
                                  .text("\(s.name): \(what), \(jpeg.width)×\(jpeg.height) px\(before ? ", before" : "")\(labelNote(s, args))")])
        }
    }

    // MARK: preview_changes

    static func previewChanges(_ snapshot: @escaping Snapshot) -> MCPTool {
        MCPTool(name: "preview_changes", title: "Preview slider changes",
                description: "The photo as it would look with some sliders moved, as a JPEG like render's, without changing the edit: the owner's photo stays as it is. Each change is a slider name and the value to set it to (not an amount to add); a value outside the slider's range is kept to it. Without mask or person, a whole-frame slider from list_controls; with mask, a mask's slider (list_masks); with person, a Portrait slider for that person or \"all\" (list_people). Sliders not named keep their values. Set scopes to also get the histogram numbers of the result, as get_scopes gives them.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "changes": changesSchema,
                        "long_edge": longEdgeSchema,
                        "region": regionSchema,
                        "scopes": ["type": "boolean", "default": false, "description": "Also the result's histogram numbers"],
                        "label_people": labelPeopleSchema,
                    ],
                    "required": ["changes"],
                ],
                readOnly: true) { args in
            let asked = try parseChanges(args)
            let longEdge = parseLongEdge(args)
            let region = try parseRegion(args["region"])
            let withScopes = args["scopes"]?.bool == true
            let s = try await snapshot("Preview with \(sliders(asked.count)) moved, \(describe(region).lowercased()), \(longEdge) px")
            let plan = ClaudePlan(try resolve(asked, s))
            let (settings, rows) = plan.apply(to: s.settings)
            let (jpeg, histogram) = try await encodedPicture(s, settings: settings, region: region, longEdge: longEdge,
                                                   scopes: withScopes, labels: labels(s, args), what: "preview")
            var content: [MCPToolResult.Content] = [
                .image(jpeg.data, mimeType: "image/jpeg"),
                .text("Preview of \(s.name), not applied: \(moved(rows, on: s.settings)). \(jpeg.width)×\(jpeg.height) px.\(labelNote(s, args))"),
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
            "properties": [
                "name": ["type": "string", "description": "A slider's name: from list_controls; with mask, a mask's slider from list_masks; with person, a Portrait slider from list_people"],
                "value": ["type": "number", "description": "The value to set it to"],
                "mask": ["type": "string", "description": "A mask's id from list_masks, or a found region's name (\"Sky\"): its mask, added if the edit has none. Omit for the whole picture"],
                "person": ["type": ["integer", "string"], "description": "A person's number from list_people (or render's label_people), or \"all\" for Portrait's All. Omit for the whole picture"],
            ],
            "required": ["name", "value"],
        ],
    ]

    static let labelPeopleSchema: JSONValue = [
        "type": "boolean", "default": false,
        "description": "Draw each person's number (as list_people and changes' person give it) beside their face, on your copy only",
    ]

    /// One change as Claude asked it: a slider's name and value, and where (`mask`, `person`).
    struct AskedChange {
        enum Person: Hashable { case all, number(Int) }
        let name: String
        let value: Double
        let mask: String?
        let person: Person?
    }

    /// `changes` as asked. Unknown names, and a mask and person together, are refused here, before
    /// the owner is asked: a mistake shouldn't put a question over their photo. Where each applies
    /// (a layer, a region, a person's face) is resolved once the photo is read (`resolve`).
    static func parseChanges(_ args: JSONValue) throws -> [AskedChange] {
        guard case .array(let items)? = args["changes"], !items.isEmpty else {
            throw MCPToolError("changes needs at least one {name, value}")
        }
        return try items.map { item -> AskedChange in
            guard let name = item["name"]?.string, let value = item["value"]?.double else {
                throw MCPToolError("Each change needs a name and a number value")
            }
            let mask = item["mask"]?.string
            var person: AskedChange.Person?
            if let p = item["person"], p != .null {
                if let word = p.string, word.caseInsensitiveCompare("all") == .orderedSame {
                    person = .all
                } else if let n = p.double ?? p.string.flatMap({ Double($0) }), n >= 1, n == n.rounded() {
                    person = .number(Int(n))
                } else {
                    throw MCPToolError("person is a number from list_people, or \"all\"")
                }
            }
            if mask != nil, person != nil { throw MCPToolError("A change has a mask or a person, not both (\(name))") }
            if person != nil {
                guard EditControls.portraitNames.contains(name.lowercased()) else {
                    throw MCPToolError("Not a Portrait slider: \(name). With person, use one of: \(PortraitControl.allCases.map(EditControls.portraitName).joined(separator: ", ")).")
                }
            } else if mask != nil {
                guard maskSlider(named: name) != nil else {
                    throw MCPToolError("Not a mask's slider: \(name). Masks' sliders are: \(MaskSlider.allCases.map(\.title).joined(separator: ", ")).")
                }
            } else if !EditControls.names.contains(name.lowercased()) {
                throw MCPToolError("Not a slider: \(name). Use names from list_controls (or set mask or person for a mask's or a person's).")
            }
            return AskedChange(name: name, value: value, mask: mask, person: person)
        }
    }

    static func maskSlider(named name: String) -> MaskSlider? {
        MaskSlider.allCases.first { $0.title.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Each asked change made a control on the photo read: a whole-frame slider, a mask's (a layer
    /// by id, or a found region's, added if there's none), or a Portrait slider for All or a
    /// person (their number in the strip). Each target and slider once, its last value.
    static func resolve(_ asked: [AskedChange], _ s: MacEditorModel.ToolSnapshot) throws -> [TargetedChange] {
        let numbers = s.faces.map { String($0.index + 1) }.joined(separator: ", ")
        let made = try asked.map { a -> TargetedChange in
            if let p = a.person {
                guard let c = EditControls.portraitControl(named: a.name) else { throw MCPToolError("Not a Portrait slider: \(a.name)") }
                switch p {
                case .all:
                    return TargetedChange(target: .portraitAll, control: EditControls.portrait(c, person: nil), value: a.value, portrait: c)
                case .number(let n):
                    guard let face = s.faces.first(where: { $0.index + 1 == n }) else {
                        throw MCPToolError(s.faces.isEmpty
                            ? "No one on this photo can be adjusted on their own: use person \"all\"."
                            : "No person \(n) on this photo. Its people are \(numbers) (list_people; render with label_people shows who is who).")
                    }
                    return TargetedChange(target: .person(number: n, face: face.key), control: EditControls.portrait(c, person: face.key),
                                          value: a.value, portrait: c)
                }
            }
            if let m = a.mask {
                guard let slider = maskSlider(named: a.name) else { throw MCPToolError("Not a mask's slider: \(a.name)") }
                func refuse(_ region: MaskRegion, _ title: String) throws {
                    guard region.sliders.contains(slider) else {
                        throw MCPToolError("\(title) has no \(slider.title) slider. Its sliders are: \(region.sliders.map(\.title).joined(separator: ", ")).")
                    }
                }
                if let id = UUID(uuidString: m), let layer = s.settings.layers.first(where: { $0.id == id }) {
                    guard !layer.region.isPeople else {
                        throw MCPToolError("\(layer.title) is Portrait's: set it with person \"all\" or a person's number.")
                    }
                    try refuse(layer.region, layer.title)
                    return TargetedChange(target: .layer(id), control: EditControls.mask(slider, layer: id, region: layer.region), value: a.value)
                }
                guard let region = ClaudeMasks.region(named: m) else {
                    throw MCPToolError("Not a mask: \(m). Use a layer's id or a found region's name from list_masks.")
                }
                try refuse(region, region.title)
                if let i = s.settings.layerIndex(region) {
                    let id = s.settings.layers[i].id
                    return TargetedChange(target: .layer(id), control: EditControls.mask(slider, layer: id, region: region), value: a.value)
                }
                guard s.masks?.has(region) == true else {
                    throw MCPToolError(s.masksFinding
                        ? "The photo's masks are still being found. Try again in a moment."
                        : "\(region.title) wasn't found in this photo: list_masks lists the regions found.")
                }
                return TargetedChange(target: .region(region), control: EditControls.mask(slider, region: region), value: a.value)
            }
            guard let c = EditControls.named(a.name, source: s.engine.source) else { throw MCPToolError("Not a slider: \(a.name)") }
            return TargetedChange(target: .whole, control: c, value: a.value)
        }
        return ClaudePlan.deduplicated(made)
    }

    /// The people's numbers and faces to draw on Claude's copy, when it asked (`label_people`).
    static func labels(_ s: MacEditorModel.ToolSnapshot, _ args: JSONValue) -> [(number: Int, square: CGRect)] {
        guard args["label_people"]?.bool == true else { return [] }
        return s.faces.map { (number: $0.index + 1, square: $0.square) }
    }

    /// What the labels say, or that there were none to draw.
    static func labelNote(_ s: MacEditorModel.ToolSnapshot, _ args: JSONValue) -> String {
        guard args["label_people"]?.bool == true else { return "" }
        return s.faces.isEmpty ? " No one on this photo can be adjusted on their own (no numbers to draw)."
            : " People numbered: \(s.faces.map { String($0.index + 1) }.joined(separator: ", "))."
    }

    // MARK: list_masks, list_people

    static func listMasks(_ snapshot: @escaping Snapshot) -> MCPTool {
        MCPTool(name: "list_masks", title: "Masks",
                description: "The edit's masks in render order: id, title, what each is made of, and each slider's value and range; then the regions found in this photo that have no mask yet (sky, subject, people…) with how much of the picture they cover. A change with mask set to an id, or to a found region's name, adjusts that mask (a region's is added if there's none). Portrait's Person and Skin are set through person instead.",
                readOnly: true) { _ in
            let s = try await snapshot("Masks")
            var described = ClaudeMasks.describe(s.settings, masks: s.masks)
            if s.masksFinding, case .object(var o) = described {
                o["finding"] = "The photo's masks are still being found: regions may be missing for now"
                described = .object(o)
            }
            return .json(described)
        }
    }

    static func listPeople(_ snapshot: @escaping Snapshot) -> MCPTool {
        MCPTool(name: "list_people", title: "People",
                description: "The people Portrait can adjust one by one, by number (largest face first, as Lightsmith's strip shows them): each with a region round their face (for render) and their own values. Render with label_people to see each number beside its face. Each person's Portrait sliders follow All's unless they have their own value. Set values for every Portrait slider's All value, name and range.",
                inputSchema: ["type": "object",
                              "properties": ["values": ["type": "boolean", "default": false, "description": "Also every Portrait slider's All value and range"]]],
                readOnly: true) { args in
            let s = try await snapshot("People in the photo")
            var described = ClaudePeople.describe(s.settings, faces: s.faces, values: args["values"]?.bool ?? false)
            if s.faces.isEmpty, case .object(var o) = described {
                o["none"] = .string(s.hasPeople
                    ? "People were found, but no one can be told apart to adjust on their own: use person \"all\""
                    : "No people were found in this photo")
                described = .object(o)
            }
            return .json(described)
        }
    }

    // MARK: propose_plan

    static func proposePlan(_ snapshot: @escaping Snapshot, editor: MacEditorModel) -> MCPTool {
        MCPTool(name: "propose_plan", title: "Propose slider changes",
                description: "Shows a set of changes to the owner in Lightsmith: the photo shows them, marked as your proposal, and the panel lists each slider's from → to under your reason, by section, mask and person. The owner can leave out any section, mask or person, then applies the rest (one step they can undo) or dismisses them; nothing changes until they apply. A new proposal replaces an open one. Before it's shown, a person's value equal to All's is set to follow All instead, and a change that changes nothing is dropped; the result reads back what's shown. This returns once it's shown: get_photo's lastProposal says later whether it's open, applied, partly applied (and what was left out), dismissed or closed (they went to another photo). Changes are as preview_changes takes them.",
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
            let plan = ClaudePlan(try resolve(asked, s))
            let listed = try await MainActor.run { () throws -> String in
                let rows = plan.apply(to: editor.settings).rows
                guard !rows.isEmpty else {
                    throw MCPToolError("Nothing to propose: every change leaves the edit as it is.")
                }
                try editor.propose(key: s.key, reason: reason, plan: plan)
                return moved(rows, on: editor.settings)
            }
            return MCPToolResult([.text("Shown to the owner on \(s.name), not applied: \(listed). They may leave out any section, mask or person, then apply the rest or dismiss it; get_photo's lastProposal says which.")])
        }
    }

    /// "1 slider", "3 sliders".
    static func sliders(_ n: Int) -> String { n == 1 ? "1 slider" : "\(n) sliders" }

    /// Each change as Claude reads it back: "Exposure 0 → 0.3", "Sky · Highlights 0 → -0.35 (adds
    /// the mask)", "Person 3 · Exposure 0 → 0.45 (their own)"; what was asked when it was kept to
    /// the slider's range.
    static func moved(_ rows: [ClaudePlan.Row], on settings: EditSettings) -> String {
        guard !rows.isEmpty else { return "nothing changes" }
        return rows.map { r in
            let c = r.change
            var name = c.name
            if case .section = r.card {} else { name = "\(r.card.title(in: settings)) · \(c.name)" }
            var text = "\(name) \(number(c.from)) → \(number(c.to))"
            if r.followsAll { text += " (follows All again: equal to All's value)" } else if r.isOwn { text += " (their own)" }
            if r.addsMask { text += " (adds the mask)" }
            if c.clamped, !r.followsAll { text += " (asked \(number(c.asked)), kept to its range)" }
            return text
        }.joined(separator: "; ")
    }

    /// A slider value as Claude sets it (raw, not as the slider shows it: the owner's panel uses
    /// `EditControl.text`): at most two decimals, no trailing zeros.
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
                               labels: [(number: Int, square: CGRect)] = [],
                               what: String) async throws -> (jpeg: (data: Data, width: Int, height: Int), histogram: Scopes.Histogram?) {
        guard let rendered = await picture(s, settings: settings, region: region, longEdge: longEdge, scopes: scopes),
              let jpeg = MCPImages.jpeg(MCPImages.labelled(rendered.image, people: labels, region: region), longEdge: longEdge) else {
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
