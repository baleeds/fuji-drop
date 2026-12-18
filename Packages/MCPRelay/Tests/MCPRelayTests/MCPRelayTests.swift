import Foundation
@testable import MCPRelay
import XCTest

final class MCPRelayTests: XCTestCase {
    private let config = RelayConfig(url: URL(string: "http://127.0.0.1:47811/mcp")!, token: "t")

    private func json(_ data: Data?) -> [String: Any]? {
        data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    private func errorMessage(_ data: Data?) -> String? {
        (json(data)?["error"] as? [String: Any])?["message"] as? String
    }

    // MARK: Command line

    func testDefaultsToLightsmithsPortWithTheTokenFromTheEnvironment() {
        XCTAssertEqual(RelayConfig.parse(arguments: [], environment: ["LIGHTSMITH_MCP_TOKEN": " abc "]),
                       .relay(RelayConfig(url: URL(string: "http://127.0.0.1:47811/mcp")!, token: "abc")))
    }

    func testArgumentsWinOverTheEnvironment() {
        XCTAssertEqual(RelayConfig.parse(arguments: ["--port", "5000", "--token", "x"],
                                         environment: ["LIGHTSMITH_MCP_TOKEN": "env", "LIGHTSMITH_MCP_PORT": "6000"]),
                       .relay(RelayConfig(url: URL(string: "http://127.0.0.1:5000/mcp")!, token: "x")))
        XCTAssertEqual(RelayConfig.parse(arguments: [], environment: ["LIGHTSMITH_MCP_PORT": "6000"]),
                       .relay(RelayConfig(url: URL(string: "http://127.0.0.1:6000/mcp")!, token: "")))
        XCTAssertEqual(RelayConfig.parse(arguments: ["--url", "http://localhost:1/mcp"], environment: [:]),
                       .relay(RelayConfig(url: URL(string: "http://localhost:1/mcp")!, token: "")))
    }

    func testCommandLineMistakesAndFlags() {
        XCTAssertEqual(RelayConfig.parse(arguments: ["--help"], environment: [:]), .help)
        XCTAssertEqual(RelayConfig.parse(arguments: ["--version"], environment: [:]), .version)
        XCTAssertEqual(RelayConfig.parse(arguments: ["--port", "nope"], environment: [:]), .invalid("--port needs a number from 1 to 65535"))
        XCTAssertEqual(RelayConfig.parse(arguments: ["--bogus"], environment: [:]), .invalid("Unknown argument --bogus"))
    }

    // MARK: Relaying

    func testRelaysTheLineAndTheAnswer() async {
        let sent = Box<Data>()
        let relay = Relay(config: config) { body in
            sent.value = body
            return RelayResponse(status: 200, body: Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8 + [0x0A]))
        }
        let reply = await relay.reply(to: Data(#"  {"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8 + [0x0D]))
        XCTAssertEqual(sent.value, Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8))
        XCTAssertEqual(reply, Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8))
    }

    func testAnAnswerOnSeveralLinesGoesBackOnOne() async {
        let relay = Relay(config: config) { _ in RelayResponse(status: 200, body: Data("{\n  \"id\": 1\n}".utf8)) }
        let reply = await relay.reply(to: Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8))
        XCTAssertEqual(reply.map { String(decoding: $0, as: UTF8.self) }, #"{"id":1}"#)
    }

    func testNotificationsAndBlankLinesGetNothing() async {
        let relay = Relay(config: config) { _ in RelayResponse(status: 202) }
        let notified = await relay.reply(to: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        XCTAssertNil(notified)
        let blank = await relay.reply(to: Data("   ".utf8))
        XCTAssertNil(blank)
    }

    func testLightsmithNotRunningIsAnErrorForTheRequest() async {
        let relay = Relay(config: config) { _ in throw RelayUnreachable("refused") }
        let reply = await relay.reply(to: Data(#"{"jsonrpc":"2.0","id":"a","method":"tools/list"}"#.utf8))
        XCTAssertEqual(json(reply)?["id"] as? String, "a")
        XCTAssertEqual(errorMessage(reply), Relay.notRunning)
        // A notification's failure has nobody to tell.
        let notified = await relay.reply(to: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        XCTAssertNil(notified)
    }

    func testTokenProblemsSayHowToFixThem() async {
        let refused = Relay(config: config) { _ in RelayResponse(status: 401, body: Data("no".utf8)) }
        let wrong = await refused.reply(to: Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8))
        XCTAssertEqual(json(wrong)?["id"] as? Int, 2)
        XCTAssertEqual(errorMessage(wrong), Relay.wrongToken)

        let tokenless = Relay(config: RelayConfig(url: config.url, token: "")) { _ in
            XCTFail("nothing should be sent without a token")
            return RelayResponse(status: 200)
        }
        let none = await tokenless.reply(to: Data(#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#.utf8))
        XCTAssertEqual(errorMessage(none), Relay.noToken)
    }

    func testOtherStatusesAndBadInput() async {
        let relay = Relay(config: config) { _ in RelayResponse(status: 403, body: Data("Forbidden origin".utf8)) }
        let forbidden = await relay.reply(to: Data(#"{"jsonrpc":"2.0","id":4,"method":"ping"}"#.utf8))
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
