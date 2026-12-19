import CoreGraphics
import Foundation
import ImageIO
@testable import LightsmithKit
import XCTest

/// The MCP server's protocol, HTTP transport and the editor's tool helpers (docs/CLAUDE-MCP-PLAN.md).
final class MCPServerTests: XCTestCase {
    private let server = MCPServer(name: "test", version: "1.0", instructions: "Use echo.", tools: [
        MCPTool(name: "echo", title: "Echo", description: "Says it back",
                inputSchema: ["type": "object", "properties": ["text": ["type": "string"]]], readOnly: true) { args in
            MCPToolResult([.text(args["text"]?.string ?? "")])
        },
        MCPTool(name: "fails", title: "Fails", description: "Always fails", readOnly: false) { _ in
            throw MCPToolError("No photo is open")
        },
    ])

    private func call(_ message: JSONValue) async -> JSONValue? {
        guard let data = await server.handle(message.encoded()) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    // MARK: Protocol

    func testInitializeAgreesOnAVersionItSpeaks() async {
        let known = await call(["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                "params": ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "c", "version": "1"]]])
        XCTAssertEqual(known?["id"], 1)
        XCTAssertEqual(known?["result"]?["protocolVersion"], "2025-06-18")
        XCTAssertEqual(known?["result"]?["serverInfo"]?["name"], "test")
        XCTAssertEqual(known?["result"]?["instructions"], "Use echo.")
        XCTAssertNotNil(known?["result"]?["capabilities"]?["tools"])

        let unknown = await call(["jsonrpc": "2.0", "id": "a", "method": "initialize", "params": ["protocolVersion": "1999-01-01"]])
        XCTAssertEqual(unknown?["id"], "a")
        XCTAssertEqual(unknown?["result"]?["protocolVersion"], .string(MCPServer.protocolVersions[0]))
    }

    func testIdGoesBackAsAWholeNumber() async {
        let data = await server.handle(Data(#"{"jsonrpc":"2.0","id":7,"method":"ping"}"#.utf8))
        XCTAssertEqual(data.map { String(decoding: $0, as: UTF8.self) }, #"{"id":7,"jsonrpc":"2.0","result":{}}"#)
    }

    func testNotificationsGetNoReply() async {
        let reply = await server.handle(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        XCTAssertNil(reply)
    }

    func testListsToolsWithReadOnlyHints() async {
        let reply = await call(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        guard case .array(let tools)? = reply?["result"]?["tools"] else { return XCTFail("no tools") }
        XCTAssertEqual(tools.map { $0["name"] }, ["echo", "fails"])
        XCTAssertEqual(tools[0]["annotations"]?["readOnlyHint"], true)
        XCTAssertEqual(tools[1]["annotations"]?["readOnlyHint"], false)
        XCTAssertEqual(tools[0]["inputSchema"]?["type"], "object")
    }

    func testCallsATool() async {
        let reply = await call(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "echo", "arguments": ["text": "hi"]]])
        XCTAssertEqual(reply?["result"]?["content"], [["type": "text", "text": "hi"]])
        XCTAssertEqual(reply?["result"]?["isError"], false)
    }

    func testAToolsFailureIsAResultClaudeCanRead() async {
        let reply = await call(["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "fails"]])
        XCTAssertNil(reply?["error"])
        XCTAssertEqual(reply?["result"]?["isError"], true)
        XCTAssertEqual(reply?["result"]?["content"], [["type": "text", "text": "No photo is open"]])
    }

    func testProtocolErrors() async {
        let unknownTool = await call(["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "nope"]])
        XCTAssertEqual(unknownTool?["error"]?["code"], .int(MCPServer.ErrorCode.invalidParams))
        let unknownMethod = await call(["jsonrpc": "2.0", "id": 6, "method": "resources/list"])
        XCTAssertEqual(unknownMethod?["error"]?["code"], .int(MCPServer.ErrorCode.methodNotFound))
        let garbage = await server.handle(Data("{not json".utf8)).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        XCTAssertEqual(garbage?["error"]?["code"], .int(MCPServer.ErrorCode.parse))
    }

    func testImagesGoAsBase64() {
        let result = MCPToolResult([.image(Data([1, 2, 3]), mimeType: "image/jpeg")]).encoded
        XCTAssertEqual(result["content"], [["type": "image", "data": "AQID", "mimeType": "image/jpeg"]])
    }

    // MARK: HTTP

    private func request(_ text: String) -> Data { Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8) }

    func testParsesARequestOnceItsBodyHasArrived() {
        let head = "POST /mcp?x=1 HTTP/1.1\nHost: 127.0.0.1\nContent-Type: application/json\nContent-Length: 4\n\n"
        XCTAssertEqual(HTTPRequest.parse(request(head) + Data("ab".utf8)), .incomplete)
        XCTAssertEqual(HTTPRequest.parse(request("POST /mcp HTTP/1.1\nHost: x")), .incomplete)
        guard case .complete(let r) = HTTPRequest.parse(request(head) + Data("abcd".utf8)) else { return XCTFail("not parsed") }
        XCTAssertEqual(r.method, "POST")
        XCTAssertEqual(r.path, "/mcp")
        XCTAssertEqual(r.headers["content-type"], "application/json")
        XCTAssertEqual(r.body, Data("abcd".utf8))
    }

    func testRefusesWhatItDoesntHandle() {
        XCTAssertEqual(HTTPRequest.parse(request("nonsense\n\n")), .invalid(status: 400))
        XCTAssertEqual(HTTPRequest.parse(request("POST /mcp HTTP/1.1\nTransfer-Encoding: chunked\n\n")), .invalid(status: 501))
        XCTAssertEqual(HTTPRequest.parse(request("POST /mcp HTTP/1.1\nContent-Length: 99999999\n\n")), .invalid(status: 413))
    }

    func testResponseBytes() {
        let bytes = HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: Data("{}".utf8)).serialized()
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self),
                       "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 2\r\nContent-Type: application/json\r\n\r\n{}")
    }

    // MARK: Gateway

    private func gatewayResponse(method: String = "POST", path: String = "/mcp", headers: [String: String], body: String = "") async -> HTTPResponse {
        await MCPHTTPGateway(server: server, token: "secret")
            .respond(to: HTTPRequest(method: method, path: path, headers: headers, body: Data(body.utf8)))
    }

    func testGatewayNeedsTheToken() async {
        let ping = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
        let none = await gatewayResponse(headers: [:], body: ping)
        XCTAssertEqual(none.status, 401)
        let wrong = await gatewayResponse(headers: ["authorization": "Bearer secreT"], body: ping)
        XCTAssertEqual(wrong.status, 401)
        let right = await gatewayResponse(headers: ["authorization": "Bearer secret"], body: ping)
        XCTAssertEqual(right.status, 200)
        XCTAssertEqual(right.headers["Content-Type"], "application/json")
    }

    func testGatewayRefusesWebPages() async {
        let auth = "Bearer secret"
        let site = await gatewayResponse(headers: ["authorization": auth, "origin": "https://evil.example"], body: "{}")
        XCTAssertEqual(site.status, 403)
        let local = await gatewayResponse(headers: ["authorization": auth, "origin": "http://localhost:6274"],
                                          body: #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        XCTAssertEqual(local.status, 200)
    }

    func testGatewayRoutes() async {
        let auth = ["authorization": "Bearer secret"]
        let notification = await gatewayResponse(headers: auth, body: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        XCTAssertEqual(notification.status, 202)
        XCTAssertTrue(notification.body.isEmpty)
        let get = await gatewayResponse(method: "GET", headers: auth)
        XCTAssertEqual(get.status, 405)
        let elsewhere = await gatewayResponse(path: "/", headers: auth)
        XCTAssertEqual(elsewhere.status, 404)
    }

    func testTokensAreLongAndFresh() {
        let a = MCPHTTPGateway.makeToken(), b = MCPHTTPGateway.makeToken()
        XCTAssertEqual(a.count, 64)
        XCTAssertNotEqual(a, b)
    }

    // MARK: Editor helpers

    func testControlsDescribeTheEditAgainstItsStart() {
        var start = EditSettings()
        start.soften = 0.2
        var edit = start
        edit.exposure = 0.3
        edit.colorStudio.density = 0.4
        guard case .array(let changed) = EditControls.describe(edit, start: start, source: nil, changedOnly: true) else { return XCTFail() }
        XCTAssertEqual(changed.map { $0["name"] }, ["Exposure", "Density"])
        XCTAssertEqual(changed[0]["value"], .number(0.3))
        XCTAssertEqual(changed[0]["unit"], "EV")
        XCTAssertEqual(changed[0]["max"], .number(3))

        guard case .array(let colour) = EditControls.describe(edit, start: start, source: nil, section: "colour") else { return XCTFail() }
        XCTAssertEqual(colour.map { $0["name"] }, ["Vibrance", "Saturation", "Density", "Soften"])
        XCTAssertEqual(colour[3]["start"], .number(0.2))
        let all = EditControls.all(for: nil)
        XCTAssertEqual(Set(all.map(\.name)).count, all.count, "names are unique")
        XCTAssertEqual(Set(all.map { $0.name.lowercased() }).union(["temperature", "tint"]), EditControls.names)
        // Paste's groups, by their titles; Face Enhance's sliders from the shared list.
        XCTAssertEqual(EditControls.sections, ["Light", "White Balance", "Color", "Look", "Detail", "Geometry", "Faces"])
        XCTAssertEqual(colour.first?["section"], "Color")
        XCTAssertEqual(all.filter { $0.section == .faces }.count, PortraitControl.faceControls.count)
        XCTAssertTrue(all.allSatisfy { !$0.help.isEmpty }, "every control says what it does")
    }

    func testApplyingChanges() {
        var start = EditSettings()
        start.exposure = 0.2
        let resolved = [("exposure", 0.5), ("Highlights", 500), ("Smooth Skin", 0.3)].compactMap { name, value in
            EditControls.named(name, source: nil).map { (control: $0, value: value) }
        }
        XCTAssertEqual(resolved.count, 3)
        let (s, changes) = EditControls.apply(resolved, to: start)
        XCTAssertEqual(s.exposure, 0.5)
        XCTAssertEqual(s.highlights, SliderRange.standard.upperBound, "kept to its range")
        XCTAssertEqual(s.faceSkin, 0.3)
        XCTAssertEqual(changes.map(\.name), ["Exposure", "Highlights", "Smooth Skin"], "the slider's own name")
        XCTAssertEqual(changes[0].from, 0.2)
        XCTAssertTrue(changes[1].clamped)
        XCTAssertFalse(changes[0].clamped)
        // Read back through the same controls.
        XCTAssertEqual(EditControls.named("Exposure", source: nil)?.get(s), 0.5)

        XCTAssertNil(EditControls.named("Sparkle", source: nil))
        XCTAssertFalse(EditControls.names.contains("sparkle"))
        // Every control sets what it reads.
        for c in EditControls.all(for: nil) {
            var e = EditSettings()
            let v = c.range.lowerBound + (c.range.upperBound - c.range.lowerBound) * 0.3
            c.set(&e, v)
            XCTAssertEqual(c.get(e), v, accuracy: 1e-9, c.name)
        }
    }

    /// White Balance's, from the photo's as shot: Temperature in kelvin, Tint as its slider;
    /// each back to as shot (nil) at its slider's middle.
    func testWhiteBalanceControls() throws {
        let source = try EditRendererTests().fixture()
        XCTAssertNil(EditControls.named("Temperature", source: nil), "only with the photo")
        let temperature = try XCTUnwrap(EditControls.named("Temperature", source: source))
        let tint = try XCTUnwrap(EditControls.named("tint", source: source))
        XCTAssertEqual(EditControls.all(for: source).map(\.section.title).firstIndex(of: "White Balance"),
                       EditControls.all(for: source).firstIndex { $0.name == "Temperature" }, "after Light")
        XCTAssertEqual(temperature.unit, "K")
        XCTAssertTrue(temperature.range.contains(source.asShotTemperature))
        XCTAssertGreaterThan(source.temperature(atSlider: 1), source.asShotTemperature, "higher kelvin is warmer, to the right")

        let asShot = EditSettings()
        XCTAssertEqual(temperature.get(asShot), source.asShotTemperature, accuracy: 1e-9)
        XCTAssertEqual(temperature.defaultValue(asShot), source.asShotTemperature, accuracy: 1e-9)
        XCTAssertEqual(tint.get(asShot), 0)

        let warmer = source.asShotTemperature + 600
        let (s, changes) = EditControls.apply([(temperature, warmer), (tint, 0.12)], to: asShot)
        XCTAssertEqual(try XCTUnwrap(s.temperature), warmer, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(s.tint), source.asShotTint + 12, accuracy: 1e-9)
        XCTAssertEqual(changes.map(\.name), ["Temperature", "Tint"])
        XCTAssertEqual(temperature.text(warmer), EditRenderer.Source.kelvinLabel(warmer))

        var back = s
        temperature.set(&back, source.asShotTemperature)
        tint.set(&back, 0)
        XCTAssertNil(back.temperature, "as shot again")
        XCTAssertNil(back.tint)
    }

    func testHistogramSummary() {
        var h = Scopes.Histogram.empty
        h.luma[0] = 10          // clipped black
        h.luma[128] = 80
        h.luma[255] = 10        // clipped white
        let s = HistogramSummary.describe(h)
        XCTAssertEqual(s["luma"]?["clippedBlackPercent"], .number(10))
        XCTAssertEqual(s["luma"]?["clippedWhitePercent"], .number(10))
        XCTAssertEqual(s["luma"]?["p50"], 128)
        XCTAssertEqual(s["luma"]?["p5"], 0)
        XCTAssertEqual(s["luma"]?["p99"], 255)
        XCTAssertEqual(s["luma"]?["mean"], .number(127.9))
        XCTAssertEqual(s["red"], .null, "an empty channel")
        guard case .array(let bins)? = s["lumaPercentIn16Bins"] else { return XCTFail() }
        XCTAssertEqual(bins.count, 16)
        XCTAssertEqual(bins[8], .number(80))
    }

    func testJPEGFitsTheLongEdgeAndNeverEnlarges() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: 400, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0.5, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
        let image = try XCTUnwrap(context.makeImage())

        let small = try XCTUnwrap(MCPImages.jpeg(image, longEdge: 100))
        XCTAssertEqual(small.width, 100)
        XCTAssertEqual(small.height, 50)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(small.data as CFData, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(decoded.width, 100)

        let same = try XCTUnwrap(MCPImages.jpeg(image, longEdge: 1000))
        XCTAssertEqual(same.width, 400)
    }

    /// Over a real socket, a reply arrives whole: head and body, then the connection closes
    /// (Dec 18: sent in two pieces, the body never went out and Claude Desktop timed out).
    func testListenerSendsTheWholeReply() async throws {
        let port = UInt16.random(in: 49_200...49_900)
        let ready = expectation(description: "listening")
        let listener = MCPHTTPListener(gateway: MCPHTTPGateway(server: server, token: "secret")) { state in
            if case .ready = state { ready.fulfill() }
        }
        listener.start(port: port)
        defer { listener.stop() }
        await fulfillment(of: [ready], timeout: 5)

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("Bearer wrong", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 401)
        XCTAssertFalse(data.isEmpty, "the body arrived")
    }
}
