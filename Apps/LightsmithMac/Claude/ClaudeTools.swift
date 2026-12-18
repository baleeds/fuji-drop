import CoreGraphics
import Foundation
import LightsmithKit

/// The tools Claude can call on the editor (docs/CLAUDE-MCP-PLAN.md), read-only for now: what's
/// open, its sliders, the picture at a size Claude picks (all of it or a part), and the
/// histogram as numbers. They read the photo open in the editor as it is at the call, and
/// render from its engine, so Claude sees what the owner sees.
enum ClaudeTools {
    static let instructions = """
        Lightsmith is a photo editor with film-stock rendering. These tools read the photo open in its editor. \
        Start with get_photo. Look with render: about 1024 px for the whole picture (larger is scaled down by the \
        model anyway, and costs more), and a region at 512-768 px to judge detail such as a face, skin, grain or \
        sharpness. Use get_scopes for exposure and clipping: its numbers are cheaper and more exact than judging \
        a picture. list_controls gives each slider's value, range, and what it does. Nothing here changes the \
        edit: propose changes as slider names and values from list_controls for the owner to make.
        """

    @MainActor
    static func all(editor: MacEditorModel) -> [MCPTool] {
        let snapshot: @Sendable () async throws -> MacEditorModel.ToolSnapshot = {
            guard let s = await MainActor.run(body: { editor.toolSnapshot }) else {
                throw MCPToolError("No photo is open in Lightsmith's editor (or it's still loading). Ask the owner to open one.")
            }
            return s
        }
        return [getPhoto(snapshot), listControls(snapshot), render(snapshot), scopes(snapshot)]
    }

    // MARK: get_photo

    static func getPhoto(_ snapshot: @escaping @Sendable () async throws -> MacEditorModel.ToolSnapshot) -> MCPTool {
        MCPTool(name: "get_photo", title: "Photo open in the editor",
                description: "The photo open in Lightsmith's editor: its name, finished size in pixels, film stock, white balance, which sliders are moved from where this photo starts, and whether it has masks or people.",
                readOnly: true) { _ in
            let s = try await snapshot()
            let e = s.settings, source = s.engine.source
            let size = e.finishedSize(of: source.size)
            var o: [String: JSONValue] = [
                "name": .string(s.name),
                "finishedSize": ["width": .int(Int(size.width)), "height": .int(Int(size.height))],
                "stock": .string(StockLibrary.stock(e.stock)?.name ?? e.stock),
                "whiteBalance": [
                    "kelvin": .int(Int(e.temperature ?? source.asShotTemperature)),
                    "tint": .rounded(e.tint ?? source.asShotTint, 1),
                    "asShot": .bool(e.temperature == nil && e.tint == nil),
                ],
                "cropped": .bool(!e.crop.isFull),
                "masks": .int(e.activeLayers.count),
                "hasPeople": .bool(s.hasPeople),
                "changedControls": EditControls.describe(e, start: s.start, changedOnly: true),
            ]
            if let v = s.variantName { o["variant"] = .string(v) }
            if s.readOnly { o["readOnly"] = "Made by a newer Lightsmith: shown, never written" }
            if s.masksFinding { o["note"] = "Masks are still being found: renders show the edit without them for now" }
            return .json(.object(o))
        }
    }

    // MARK: list_controls

    static func listControls(_ snapshot: @escaping @Sendable () async throws -> MacEditorModel.ToolSnapshot) -> MCPTool {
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
            let s = try await snapshot()
            return .json(EditControls.describe(s.settings, start: s.start, section: args["section"]?.string,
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

    static func render(_ snapshot: @escaping @Sendable () async throws -> MacEditorModel.ToolSnapshot) -> MCPTool {
        MCPTool(name: "render", title: "Render the picture",
                description: "The photo as edited (or as before any edit) as a JPEG, fitted to long_edge pixels. Give a region to see part of it at higher detail; the region is rendered from the full-resolution RAW.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "long_edge": ["type": "integer", "minimum": 128, "maximum": 2048, "default": 1024,
                                      "description": "The picture's long side in pixels"],
                        "region": regionSchema,
                        "before": ["type": "boolean", "default": false, "description": "The photo before any edit, for comparison"],
                    ],
                ],
                readOnly: true) { args in
            let s = try await snapshot()
            let longEdge = Int(min(max(args["long_edge"]?.double ?? 1024, 128), 2048))
            let region = try parseRegion(args["region"])
            let settings = args["before"]?.bool == true ? s.settings.before : s.settings
            guard let rendered = await picture(s, settings: settings, region: region, longEdge: longEdge, scopes: false)?.image,
                  let jpeg = MCPImages.jpeg(rendered, longEdge: longEdge) else {
                throw MCPToolError("The render didn't finish: the editor may have moved to another photo. Try again.")
            }
            let what = region.map { String(format: "region x %.2f y %.2f w %.2f h %.2f", $0.minX, $0.minY, $0.width, $0.height) }
                ?? "whole picture"
            return MCPToolResult([.image(jpeg.data, mimeType: "image/jpeg"),
                                  .text("\(s.name): \(what), \(jpeg.width)×\(jpeg.height) px\(args["before"]?.bool == true ? ", before" : "")")])
        }
    }

    // MARK: get_scopes

    static func scopes(_ snapshot: @escaping @Sendable () async throws -> MacEditorModel.ToolSnapshot) -> MCPTool {
        MCPTool(name: "get_scopes", title: "Histogram as numbers",
                description: "The edited picture's histogram as numbers: per channel (luma, red, green, blue) the mean, percentiles and the percentage clipped to black and to white, on the 0-255 sRGB scale; and luma in 16 bins. Give a region to measure only that part (a face, the sky).",
                inputSchema: ["type": "object", "properties": ["region": regionSchema]],
                readOnly: true) { args in
            let s = try await snapshot()
            let region = try parseRegion(args["region"])
            guard let histogram = await picture(s, settings: s.settings, region: region, longEdge: 768, scopes: true)?.histogram else {
                throw MCPToolError("The measure didn't finish: the editor may have moved to another photo. Try again.")
            }
            return .json(HistogramSummary.describe(histogram))
        }
    }

    // MARK: Rendering

    /// `settings` on the photo, all of it or `region`, at about `longEdge`: a whole picture no
    /// larger than the preview from the preview decode (no file read, nothing the editor holds
    /// is moved); anything else from the full RAW, as the zoomed view is.
    static func picture(_ s: MacEditorModel.ToolSnapshot, settings: EditSettings, region: CGRect?, longEdge: Int,
                        scopes: Bool) async -> (image: CGImage, histogram: Scopes.Histogram?)? {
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
