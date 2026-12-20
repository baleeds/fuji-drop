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
        sharpness. Use get_scopes for exposure, clipping and colour: its numbers are cheaper and more exact than \
        judging a picture. It measures the whole picture, or through a mask or a person (or only their skin), \
        several at once to compare: how bright a face is against the rest, whether skin is too red. list_controls gives each slider's value, range, and what it does. list_masks gives the edit's \
        masks and the regions found in the photo (sky, subject, people…); a change with mask set adjusts one \
        (naming a found region adds its mask). Masks are only adjusted: never drawn, reshaped or inverted. \
        list_people gives the people Portrait can adjust one by one, by number; render with label_people draws \
        each number beside its face, so you can tell who is who. Each person's Portrait sliders follow All's \
        (person "all") unless that person has their own value; a value set equal to All's follows All again. \
        preview_changes renders the photo with values you choose, to check an idea before suggesting it, without \
        changing the edit; it can also choose a film stock (list_stocks) and a crop. For white balance, \
        neutral_white_balance gives the Temperature and Tint that make a point grey. A change that would show \
        nothing on this photo is refused with why, never shown as made. When you have changes to suggest, send them with propose_plan: Lightsmith shows them \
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
        return [getPhoto(snapshot), listControls(snapshot), listMasks(snapshot), listPeople(snapshot), listStocks(snapshot),
                render(snapshot), scopes(snapshot), neutralWhiteBalance(snapshot), previewChanges(snapshot),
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
                    "kelvin": .int(Int(source.temperature(of: e))),
                    // As the Tint control takes it (−1…1 from as shot).
                    "tint": .rounded(source.tintSlider(source.tint(of: e))),
                    "asShot": .bool(e.temperature == nil && e.tint == nil),
                ],
                "cropped": .bool(!e.crop.isFull),
                "crop": .string(ClaudeCrop.describe(e.shownCrop, pictureSize: e.orientedSize(source.size))),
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
                        "uncropped": ["type": "boolean", "default": false,
                                      "description": "The whole picture as if there were no crop: what a crop's rectangle is given in (region too, then)"],
                        "label_people": labelPeopleSchema,
                    ],
                ],
                readOnly: true) { args in
            let longEdge = parseLongEdge(args)
            let region = try parseRegion(args["region"])
            let before = args["before"]?.bool == true, uncropped = args["uncropped"]?.bool == true
            let s = try await snapshot("\(describe(region)), \(longEdge) px\(before ? ", before the edit" : "")\(uncropped ? ", uncropped" : "")")
            var settings = before ? s.settings.before : s.settings
            if uncropped { settings.crop = .full }
            let jpeg = try await encodedPicture(s, settings: settings, region: region, longEdge: longEdge,
                                                labels: labels(s, args, settings: settings), what: "render")
            let what = region.map { String(format: "region x %.2f y %.2f w %.2f h %.2f", $0.minX, $0.minY, $0.width, $0.height) }
                ?? "whole picture"
            return MCPToolResult([.image(jpeg.data, mimeType: "image/jpeg"),
                                  .text("\(s.name): \(what), \(jpeg.width)×\(jpeg.height) px\(before ? ", before" : "")\(uncropped ? ", uncropped" : "")\(labelNote(s, args))")])
        }
    }

    // MARK: preview_changes

    static func previewChanges(_ snapshot: @escaping Snapshot) -> MCPTool {
        MCPTool(name: "preview_changes", title: "Preview slider changes",
                description: "The photo as it would look with some sliders moved, a film stock chosen or a crop, as a JPEG like render's, without changing the edit: the owner's photo stays as it is. Each change is a slider name and the value to set it to, or by, an amount to add to it; a value outside the slider's range is kept to it. Without mask or person, a whole-frame slider from list_controls; with mask, a mask's slider (list_masks); with person, a Portrait slider for that person or \"all\" (list_people). Sliders not named keep their values. The stock is made first, then the crop, then the sliders. The result says what moved, every slider the stock moved too, and how much of the picture each mask or person changed covers; a change that would show nothing is refused. Set scopes (or give targets) to also get the result's numbers as get_scopes gives them, measured on the whole result (region crops them).",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "changes": changesSchema,
                        "stock": stockSchema,
                        "crop": cropSchema,
                        "long_edge": longEdgeSchema,
                        "region": regionSchema,
                        "scopes": ["type": "boolean", "default": false, "description": "Also the result's numbers, as get_scopes gives them"],
                        "targets": targetsSchema,
                        "label_people": labelPeopleSchema,
                    ],
                ],
                readOnly: true) { args in
            let asked = try Asked(args)
            let longEdge = parseLongEdge(args)
            let region = try parseRegion(args["region"])
            let targets = try ScopeTarget.parse(args)
            let withScopes = args["scopes"]?.bool == true || args["targets"].map { $0 != .null } == true
            let s = try await snapshot("Preview with \(asked.summary), \(describe(region).lowercased()), \(longEdge) px")
            let plan = try resolved(asked, s)
            let (settings, rows) = plan.apply(to: s.settings)
            let covered = try await reach(plan, s, settings: settings)
            let jpeg = try await encodedPicture(s, settings: settings, region: region, longEdge: longEdge,
                                                labels: labels(s, args, settings: settings), what: "preview")
            var content: [MCPToolResult.Content] = [
                .image(jpeg.data, mimeType: "image/jpeg"),
                .text("Preview of \(s.name), not applied: \(moved(rows, on: s.settings)).\(reachNote(covered, on: settings)) \(jpeg.width)×\(jpeg.height) px.\(labelNote(s, args))"),
            ]
            if withScopes {
                content.append(.text(try await measured(s, settings: settings, region: region, targets: targets).jsonString))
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
                "by": ["type": "number", "description": "Instead of value: an amount to add to its value as it is (0.1 nudges it up)"],
                "mask": ["type": "string", "description": "A mask's id from list_masks, or a found region's name (\"Sky\"): its mask, added if the edit has none. Omit for the whole picture"],
                "person": ["type": ["integer", "string"], "description": "A person's number from list_people (or render's label_people), or \"all\" for Portrait's All. Omit for the whole picture"],
            ],
            "required": ["name"],
        ],
    ]

    static let stockSchema: JSONValue = [
        "type": "string",
        "description": "A film stock's name from list_stocks, chosen before the changes are made. It starts its own grain, halation and Intensity; set those in changes to keep your own",
    ]

    static let cropSchema: JSONValue = [
        "description": .string("\"none\" for no crop, or {x, y, width, height} (0-1, top-left origin) in the picture before any crop as render with uncropped shows it, and/or aspect (width:height, such as \(AskedCrop.aspects.joined(separator: ", "))). With an aspect, the rectangle is trimmed to it about its centre; an aspect alone is the largest crop of it, centred."),
        "oneOf": [
            ["type": "string", "enum": ["none"]],
            [
                "type": "object",
                "properties": [
                    "x": ["type": "number"], "y": ["type": "number"], "width": ["type": "number"], "height": ["type": "number"],
                    "aspect": ["type": "string"],
                ],
            ],
        ],
    ]

    /// A preview's or a proposal's changes as asked: the sliders, the stock and the crop.
    struct Asked {
        let changes: [AskedChange]
        let stock: String?
        let crop: AskedCrop?

        init(_ args: JSONValue) throws {
            changes = try ClaudePlan.parse(args)
            stock = args["stock"]?.string
            crop = try AskedCrop.parse(args["crop"])
            if args["stock"].map({ $0 != .null }) == true, stock == nil { throw MCPToolError("stock is a film stock's name from list_stocks") }
            if changes.isEmpty, stock == nil, crop == nil {
                throw MCPToolError("Give changes (at least one {name, value or by}), a stock or a crop")
            }
        }

        /// "3 sliders, a film stock and a crop": for the owner's question and log.
        var summary: String {
            var parts = changes.isEmpty ? [] : [ClaudeTools.sliders(changes.count)]
            if stock != nil { parts.append("a film stock") }
            if crop != nil { parts.append("a crop") }
            return parts.count < 2 ? parts.joined() : parts.dropLast().joined(separator: ", ") + " and " + parts.last!
        }
    }

    static let labelPeopleSchema: JSONValue = [
        "type": "boolean", "default": false,
        "description": "Draw each person's number (as list_people and changes' person give it) beside their face, on your copy only",
    ]

    /// The asked changes as a plan on the photo read (`ClaudePlan.resolve`).
    static func resolved(_ asked: Asked, _ s: MacEditorModel.ToolSnapshot) throws -> ClaudePlan {
        try ClaudePlan.resolve(asked.changes, stock: asked.stock, crop: asked.crop, stocks: s.stocks, settings: s.settings,
                               masks: s.masks, masksFinding: s.masksPending, faces: s.faces, source: s.engine.source)
    }

    /// How much of the finished picture (`settings`, the plan made) each mask and person the plan
    /// changes covers, from the editor's overlay for it made alone. One covering none is refused:
    /// its change would show nothing. Left out when it can't be measured.
    static func reach(_ plan: ClaudePlan, _ s: MacEditorModel.ToolSnapshot, settings: EditSettings) async throws -> [(card: ProposalCard, coverage: Double)] {
        var out: [(card: ProposalCard, coverage: Double)] = []
        let engine = s.engine, masks = s.masks
        for card in plan.cards {
            let target: ScopeTarget
            switch card {
            case .layer(let id): target = ScopeTarget(.mask(id.uuidString))
            case .region(let r): target = ScopeTarget(.mask(r.title))
            case .portraitAll: target = ScopeTarget(.person(.all, skinOnly: false))
            case .person(let n, _): target = ScopeTarget(.person(.number(n), skinOnly: false))
            case .section, .stock, .crop: continue
            }
            // Resolved as the plan was: an error here is the plan's own.
            let made = try target.resolve(settings: settings, masks: masks, masksFinding: s.masksPending, faces: s.faces)
            guard let mask = made.mask else { continue }
            let person = made.person
            let coverage = await Background.editor {
                overlay(engine, settings: settings, masks: masks, mask: mask, person: person).flatMap { WeightedScopes.coverage($0) }
            }
            guard let coverage else { continue }
            // None at all: a distant person is a few hundredths of a percent, and counts.
            if coverage < 1e-6 {
                let title = card.title(in: settings)
                if card.face != nil {
                    throw MCPToolError("\(title) covers none of the picture (their share of the people is empty, or cropped out), so a change to them would show nothing. Nothing was changed. Try All, or a mask over them.")
                } else if card == .portraitAll {
                    throw MCPToolError("The people cover none of the picture, so a change to All would show nothing. Nothing was changed.")
                }
                throw MCPToolError("The \(title) mask covers none of the picture, so a change to it would show nothing. Nothing was changed.")
            }
            out.append((card, coverage))
        }
        return out
    }

    /// The editor's overlay for `mask` (and `person`'s share of it) on `settings`, made aside: the
    /// weight Claude's measures read. On the editor's queue.
    static func overlay(_ engine: PhotoEngine, settings: EditSettings, masks: EditMasks?, mask: Mask, person: Int?) -> CGImage? {
        var request = PhotoEngine.RenderRequest(settings: settings, masks: masks, overlay: .coverage(of: mask, person: person),
                                                interactive: false)
        request.keepsOverlay = false
        return engine.renderOverlay(request)
    }

    /// " Reach: Sky 31 % of the picture, Person 3 2.1 %."
    static func reachNote(_ covered: [(card: ProposalCard, coverage: Double)], on settings: EditSettings) -> String {
        guard !covered.isEmpty else { return "" }
        let parts = covered.enumerated().map { i, c in
            String(format: "%@ %.1f%%%@", c.card.title(in: settings), c.coverage * 100, i == 0 ? " of the picture" : "")
        }
        return " Reach: " + parts.joined(separator: ", ") + "."
    }

    /// The people's numbers and faces to draw on Claude's copy, when it asked (`label_people`).
    /// Placed on `settings`, the edit rendered: a preview's Straighten or Upright moves the faces.
    static func labels(_ s: MacEditorModel.ToolSnapshot, _ args: JSONValue, settings: EditSettings) -> [(number: Int, square: CGRect)] {
        guard args["label_people"]?.bool == true, !s.faces.isEmpty else { return [] }
        let numbers = Set(s.faces.map(\.number))
        let faces = settings == s.settings ? s.faces
            : settings.portraitFaces(found: s.masks, source: s.engine.source.size).filter { numbers.contains($0.number) }
        return faces.map { (number: $0.number, square: $0.square) }
    }

    /// What the labels say, or that there were none to draw.
    static func labelNote(_ s: MacEditorModel.ToolSnapshot, _ args: JSONValue) -> String {
        guard args["label_people"]?.bool == true else { return "" }
        return s.faces.isEmpty ? " No one on this photo can be adjusted on their own (no numbers to draw)."
            : " People numbered: \(s.faces.map { String($0.number) }.joined(separator: ", "))."
    }

    // MARK: list_masks, list_people

    static func listMasks(_ snapshot: @escaping Snapshot) -> MCPTool {
        MCPTool(name: "list_masks", title: "Masks",
                description: "The edit's masks in render order: id, title, what each is made of, and each slider's value and range; then the regions found in this photo that have no mask yet (sky, subject, people…) with how much of the picture they cover. A change with mask set to an id, or to a found region's name, adjusts that mask (a region's is added if there's none). Portrait's Person and Skin are set through person instead.",
                readOnly: true) { _ in
            let s = try await snapshot("Masks")
            var described = ClaudeMasks.describe(s.settings, masks: s.masks)
            if s.masksPending, case .object(var o) = described {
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
                o["none"] = .string(s.masksPending
                    ? "The photo's people are still being found. Try again in a moment."
                    : s.hasPeople
                    ? "People were found, but no one can be told apart to adjust on their own: use person \"all\""
                    : "No people were found in this photo")
                described = .object(o)
            }
            return .json(described)
        }
    }

    // MARK: list_stocks, neutral_white_balance

    static func listStocks(_ snapshot: @escaping Snapshot) -> MCPTool {
        MCPTool(name: "list_stocks", title: "Film stocks",
                description: "The film stocks this Lightsmith can choose for the photo, by name, each with what it is, and which is the photo's now. Give one as stock in preview_changes or propose_plan.",
                readOnly: true) { _ in
            let s = try await snapshot("Film stocks")
            return .json(ClaudeStocks.describe(s.stocks, settings: s.settings))
        }
    }

    static func neutralWhiteBalance(_ snapshot: @escaping Snapshot) -> MCPTool {
        MCPTool(name: "neutral_white_balance", title: "White balance from a neutral point",
                description: "The Temperature and Tint (as list_controls gives them) that make one point of the photo neutral grey, as Lightsmith's white balance dropper does: give a point on something that should be grey or white in the photo's light (a grey sweater, a white wall), well inside it, not in a highlight or a deep shadow. x and y are 0-1 from the top left of the picture as render shows it. Nothing changes: use the values in preview_changes or propose_plan.",
                inputSchema: [
                    "type": "object",
                    "properties": ["x": ["type": "number"], "y": ["type": "number"]],
                    "required": ["x", "y"],
                ],
                readOnly: true) { args in
            guard let x = args["x"]?.double, let y = args["y"]?.double, (0...1).contains(x), (0...1).contains(y) else {
                throw MCPToolError("x and y are each 0-1, from the top left of the picture")
            }
            let s = try await snapshot("White balance from one point")
            let source = s.engine.source, current = s.settings
            let point = EditRenderer.decodedPoint(CGPoint(x: x, y: y), settings: current, size: source.size, cropShown: true)
            guard let wb = await Background.editorRAW({ EditRenderer.neutralWhiteBalance(source, at: point, settings: current) }) else {
                throw MCPToolError("Too dark or too bright there to set white balance from: pick a light grey or white point, out of the highlights.")
            }
            var made = current
            (made.temperature, made.tint) = (wb.temperature, wb.tint)
            let temperature = EditControls.temperature(source), tint = EditControls.tint(source)
            return .json([
                "temperature": .int(Int(temperature.get(made).rounded())),
                "tint": .rounded(tint.get(made)),
                "now": ["temperature": .int(Int(temperature.get(current).rounded())), "tint": .rounded(tint.get(current))],
                "note": "Set these as Temperature and Tint to make that point neutral. A point lit by other light (shade, a lamp) gives that light's balance.",
            ])
        }
    }

    // MARK: propose_plan

    static func proposePlan(_ snapshot: @escaping Snapshot, editor: MacEditorModel) -> MCPTool {
        MCPTool(name: "propose_plan", title: "Propose slider changes",
                description: "Shows a set of changes to the owner in Lightsmith: the photo shows them, marked as your proposal, and the panel lists each slider's from → to under your reason, by section (the film stock and the crop each their own), mask and person. The owner can leave out any section, mask or person, then applies the rest (one step they can undo) or dismisses them; nothing changes until they apply. A new proposal replaces an open one. Before it's shown, a person's value equal to All's is set to follow All instead, and a change that changes nothing is dropped; a change that would show nothing on this photo is refused. The result reads back what's shown, every slider a stock moves too. This returns once it's shown: get_photo's lastProposal says later whether it's open, applied, partly applied (and what was left out), dismissed or closed (they went to another photo). Changes, stock and crop are as preview_changes takes them.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "changes": changesSchema,
                        "stock": stockSchema,
                        "crop": cropSchema,
                        "reason": ["type": "string", "description": "Why, in a sentence or two the owner reads over the changes"],
                    ],
                    "required": ["reason"],
                ],
                readOnly: false) { args in
            let asked = try Asked(args)
            let reason = args["reason"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let s = try await snapshot("Proposal with \(asked.summary) to change")
            let plan = try resolved(asked, s)
            _ = try await reach(plan, s, settings: plan.apply(to: s.settings).settings)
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
            let c: EditControls.Change
            switch r.value {
            case .choice(let from, let to): return "\(r.label(in: settings)) \(from) → \(to)"
            case .slider(let change): c = change
            }
            var text = "\(r.label(in: settings)) \(number(c.from)) → \(number(c.to))"
            if r.withStock { return text + " (the stock's own: set it in changes to keep yours)" }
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
        MCPTool(name: "get_scopes", title: "Measure the picture",
                description: "The edited picture measured, as numbers, for each target: per channel (luma, red, green, blue) the mean, percentiles and the percentage clipped to black and to white, on the 0-255 sRGB scale; luma in 16 bins; the mean brightness in stops from mid grey; and the mean colour's hue, saturation and offset from the skin-tone line. A target is the whole picture, a mask, or a person (or everyone, or only their skin): each pixel counts as much as the mask covers it. Give several to compare (a face against the whole picture, one person against another). A region measures only that part of each.",
                inputSchema: ["type": "object", "properties": ["targets": targetsSchema, "region": regionSchema]],
                readOnly: true) { args in
            let targets = try ScopeTarget.parse(args)
            let region = try parseRegion(args["region"])
            let s = try await snapshot(targets.count > 1 ? "Measures of \(targets.count) parts of the picture"
                                       : region == nil && targets == [ScopeTarget(.whole)] ? "Histogram" : "Histogram of a part of the picture")
            return .json(try await measured(s, settings: s.settings, region: region, targets: targets))
        }
    }

    static let targetsSchema: JSONValue = [
        "type": "array", "minItems": 1, "maxItems": .int(ScopeTarget.most),
        "description": "What to measure, each on its own: {} is the whole picture; {mask} a mask; {person} a person, or \"all\" for everyone, with skin_only for only their skin. Default: the whole picture.",
        "items": [
            "type": "object",
            "properties": [
                "mask": ["type": "string", "description": "A mask's id from list_masks, or a found region's name (\"Sky\"): its layer if the edit has one, else the region as found"],
                "person": ["type": ["integer", "string"], "description": "A person's number from list_people (or render's label_people), or \"all\" for everyone"],
                "skin_only": ["type": "boolean", "default": false, "description": "With person: only their skin"],
            ],
        ],
    ]

    /// `targets` measured on `settings`, whole picture or `region`: each pixel weighed by the
    /// target's mask (`WeightedScopes`), from the preview-sized picture and the mask laid over it.
    static func measured(_ s: MacEditorModel.ToolSnapshot, settings: EditSettings, region: CGRect?,
                         targets: [ScopeTarget]) async throws -> JSONValue {
        let made = try targets.map { try $0.resolve(settings: settings, masks: s.masks, masksFinding: s.masksPending, faces: s.faces) }
        let unfinished = MCPToolError("The measure didn't finish: the editor may have moved to another photo. Try again.")
        guard let shown = await picture(s, settings: settings, region: nil, longEdge: WeightedScopes.longEdge) else {
            throw unfinished
        }
        let engine = s.engine, masks = s.masks
        var measures: [JSONValue] = []
        for target in made {
            let mask = target.mask, person = target.person
            let measure = await Background.editor { () -> WeightedScopes.Measurement? in
                var weight: CGImage?
                if let mask {
                    weight = overlay(engine, settings: settings, masks: masks, mask: mask, person: person)
                    guard weight != nil else { return nil }
                }
                return WeightedScopes.measure(shown, weight: weight, region: region)
            }
            guard let measure else { throw unfinished }
            guard case .object(var o) = WeightedScopes.describe(measure) else { continue }
            o["target"] = .string(target.title)
            measures.append(.object(o))
        }
        return [
            "measured": .string(describe(region)),
            "targets": .array(measures),
            "note": .string(WeightedScopes.note),
        ]
    }

    // MARK: Rendering

    /// `picture` as a JPEG fitted to `longEdge`; `what` names it in the error when it doesn't
    /// finish.
    static func encodedPicture(_ s: MacEditorModel.ToolSnapshot, settings: EditSettings, region: CGRect?, longEdge: Int,
                               labels: [(number: Int, square: CGRect)] = [],
                               what: String) async throws -> (data: Data, width: Int, height: Int) {
        guard let rendered = await picture(s, settings: settings, region: region, longEdge: longEdge),
              let jpeg = MCPImages.jpeg(MCPImages.labelled(rendered, people: labels, region: region), longEdge: longEdge) else {
            throw MCPToolError("The \(what) didn't finish: the editor may have moved to another photo. Try again.")
        }
        return jpeg
    }

    /// `settings` on the photo, all of it or `region`, at about `longEdge`: a whole picture no
    /// larger than the preview from the preview decode (no file read, nothing the editor holds
    /// is moved); anything else from the full RAW, as the zoomed view is.
    static func picture(_ s: MacEditorModel.ToolSnapshot, settings: EditSettings, region: CGRect?,
                        longEdge: Int) async -> CGImage? {
        // The editor's own preview of this edit, when it's big enough: nothing rendered, and the
        // owner's next render doesn't wait behind Claude's.
        if region == nil, settings == s.settings, let shown = s.shown, max(shown.width, shown.height) >= longEdge {
            return shown
        }
        let engine = s.engine, masks = s.masks
        if region == nil, Double(longEdge) <= s.previewLongEdge {
            return await Background.editor {
                engine.render(PhotoEngine.RenderRequest(settings: settings, masks: masks, scopes: false, interactive: false))?.image
            }
        }
        let analysis = s.analysis
        return await Background.editorRAW {
            engine.renderDetail(settings: settings, region: region ?? PhotoEngine.wholePicture, longEdge: Double(longEdge),
                                analysis: engine.analysis(for: settings) ?? analysis, masks: masks, scopes: false)?.image
        }
    }

    static func parseRegion(_ value: JSONValue?) throws -> CGRect? {
        try MCPRegion.parse(value, name: "region", minimum: 0.01)
    }
}
