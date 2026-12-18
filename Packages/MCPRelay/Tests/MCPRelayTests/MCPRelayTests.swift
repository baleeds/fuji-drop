import Foundation
@testable import MCPRelay
import XCTest

final class MCPRelayTests: XCTestCase {
    private let config = RelayConfig(token: "t")
    private static let endpoint = URL(string: "http://127.0.0.1:47811/mcp")!

    private func json(_ data: Data?) -> [String: Any]? {
        data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    private func errorMessage(_ data: Data?) -> String? {
        (json(data)?["error"] as? [String: Any])?["message"] as? String
    }

    private let ping = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)

    // MARK: Command line

    func testNothingGivenLeavesItToTheAppGroup() {
        XCTAssertEqual(RelayConfig.parse(arguments: [], environment: [:]), .relay(RelayConfig()))
    }

    func testArgumentsWinOverTheEnvironment() {
        XCTAssertEqual(RelayConfig.parse(arguments: ["--port", "5000", "--token", "x"],
                                         environment: ["LIGHTSMITH_MCP_TOKEN": "env", "LIGHTSMITH_MCP_PORT": "6000"]),
                       .relay(RelayConfig(url: URL(string: "http://127.0.0.1:5000/mcp")!, token: "x")))
        XCTAssertEqual(RelayConfig.parse(arguments: [], environment: ["LIGHTSMITH_MCP_PORT": "6000", "LIGHTSMITH_MCP_TOKEN": " abc "]),
                       .relay(RelayConfig(url: URL(string: "http://127.0.0.1:6000/mcp")!, token: "abc")))
        XCTAssertEqual(RelayConfig.parse(arguments: ["--url", "http://localhost:1/mcp", "--token", " "], environment: [:]),
                       .relay(RelayConfig(url: URL(string: "http://localhost:1/mcp")!)))
    }

    func testCommandLineMistakesAndFlags() {
        XCTAssertEqual(RelayConfig.parse(arguments: ["--help"], environment: [:]), .help)
        XCTAssertEqual(RelayConfig.parse(arguments: ["--version"], environment: [:]), .version)
        XCTAssertEqual(RelayConfig.parse(arguments: ["--port", "nope"], environment: [:]), .invalid("--port needs a number from 1 to 65535"))
        XCTAssertEqual(RelayConfig.parse(arguments: ["--bogus"], environment: [:]), .invalid("Unknown argument --bogus"))
    }

    func testWhatsGivenWinsOverWhatsShared() {
        let shared = SharedSettings.Values(port: 5555, token: "shared", enabled: true)
        let none = RelayConfig().resolved(with: shared)
        XCTAssertEqual(none.url, URL(string: "http://127.0.0.1:5555/mcp")!)
        XCTAssertEqual(none.token, "shared")
        let given = RelayConfig(url: Self.endpoint, token: "mine").resolved(with: shared)
        XCTAssertEqual(given.url, Self.endpoint)
        XCTAssertEqual(given.token, "mine")
        let nothing = RelayConfig().resolved(with: nil)
        XCTAssertEqual(nothing.url, Self.endpoint)
        XCTAssertNil(nothing.token)
    }

    // MARK: Shared settings

    func testReadsWhatLightsmithShares() throws {
        let suite = "MCPRelayTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(SharedSettings.read(from: defaults), SharedSettings.Values(port: nil, token: nil, enabled: false))
        defaults.set(6001, forKey: SharedSettings.portKey)
        defaults.set("tok", forKey: SharedSettings.tokenKey)
        defaults.set(true, forKey: SharedSettings.enabledKey)
        XCTAssertEqual(SharedSettings.read(from: defaults), SharedSettings.Values(port: 6001, token: "tok", enabled: true))
    }

    // MARK: Relaying

    func testRelaysTheLineAndTheAnswer() async {
        let sent = Box<(Data, URL, String)>()
        let relay = Relay(config: config) { body, url, token in
            sent.value = (body, url, token)
            return RelayResponse(status: 200, body: Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8 + [0x0A]))
        }
        let reply = await relay.reply(to: Data(#"  {"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8 + [0x0D]))
        XCTAssertEqual(sent.value?.0, ping)
        XCTAssertEqual(sent.value?.1, Self.endpoint)
        XCTAssertEqual(sent.value?.2, "t")
        XCTAssertEqual(reply, Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8))
    }

    func testUsesTheSharedTokenAsItIsAtEachRequest() async {
        let shared = Box<SharedSettings.Values>()
        let tokens = Box<[String]>()
        tokens.value = []
        let relay = Relay(config: RelayConfig(), shared: { shared.value }) { _, _, token in
            tokens.value?.append(token)
            return RelayResponse(status: 202)
        }
        shared.value = SharedSettings.Values(port: nil, token: "first", enabled: true)
        _ = await relay.reply(to: ping)
        shared.value = SharedSettings.Values(port: nil, token: "second", enabled: true)
        _ = await relay.reply(to: ping)
        XCTAssertEqual(tokens.value, ["first", "second"])
    }

    func testAnAnswerOnSeveralLinesGoesBackOnOne() async {
        let relay = Relay(config: config) { _, _, _ in RelayResponse(status: 200, body: Data("{\n  \"id\": 1\n}".utf8)) }
        let reply = await relay.reply(to: ping)
        XCTAssertEqual(reply.map { String(decoding: $0, as: UTF8.self) }, #"{"id":1}"#)
    }

    func testNotificationsAndBlankLinesGetNothing() async {
        let relay = Relay(config: config) { _, _, _ in RelayResponse(status: 202) }
        let notified = await relay.reply(to: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        XCTAssertNil(notified)
        let blank = await relay.reply(to: Data("   ".utf8))
        XCTAssertNil(blank)
    }

    func testLightsmithNotRunningIsAnErrorForTheRequest() async {
        let relay = Relay(config: config) { _, _, _ in throw URLError(.cannotConnectToHost) }
        let reply = await relay.reply(to: Data(#"{"jsonrpc":"2.0","id":"a","method":"tools/list"}"#.utf8))
        XCTAssertEqual(json(reply)?["id"] as? String, "a")
        XCTAssertEqual(errorMessage(reply), Relay.notRunning)
        // A notification's failure has nobody to tell.
        let notified = await relay.reply(to: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        XCTAssertNil(notified)
    }

    func testTurnedOffInLightsmithSaysSo() async {
        let relay = Relay(config: RelayConfig(), shared: { SharedSettings.Values(port: nil, token: "t", enabled: false) }) { _, _, _ in
            throw URLError(.cannotConnectToHost)
        }
        let reply = await relay.reply(to: ping)
        XCTAssertEqual(errorMessage(reply), Relay.turnedOff)
    }

    func testTokenProblemsSayHowToFixThem() async {
        let refused = Relay(config: config) { _, _, _ in RelayResponse(status: 401, body: Data("no".utf8)) }
        let wrong = await refused.reply(to: Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8))
        XCTAssertEqual(json(wrong)?["id"] as? Int, 2)
        XCTAssertEqual(errorMessage(wrong), Relay.wrongToken)

        let tokenless = Relay(config: RelayConfig()) { _, _, _ in
            XCTFail("nothing should be sent without a token")
            return RelayResponse(status: 200)
        }
        let none = await tokenless.reply(to: ping)
        XCTAssertEqual(errorMessage(none), Relay.noToken)
    }

    func testOtherStatusesAndBadInput() async {
        let relay = Relay(config: config) { _, _, _ in RelayResponse(status: 403, body: Data("Forbidden origin".utf8)) }
        let forbidden = await relay.reply(to: ping)
        XCTAssertEqual(errorMessage(forbidden), "Lightsmith answered HTTP 403: Forbidden origin")
        let garbage = await relay.reply(to: Data("{oops".utf8))
        XCTAssertTrue(json(garbage)?["id"] is NSNull)
        XCTAssertEqual((json(garbage)?["error"] as? [String: Any])?["code"] as? Int, Relay.parseError)
    }

    // MARK: Framing

    func testFramesAtNewlinesOnly() {
        var framer = NewlineFramer()
        let input = Data("{\"a\":\"x\u{2028}y\"}\n{\"b\":1}\npartial".utf8)
        let lines = input.compactMap { framer.append($0) }
        XCTAssertEqual(lines.map { String(decoding: $0, as: UTF8.self) }, ["{\"a\":\"x\u{2028}y\"}", "{\"b\":1}"])
        XCTAssertEqual(framer.finish().map { String(decoding: $0, as: UTF8.self) }, "partial")
        XCTAssertNil(framer.finish())
    }
}

/// A value a `@Sendable` closure can set, for checking what it was given.
private final class Box<T>: @unchecked Sendable {
    var value: T?
}
