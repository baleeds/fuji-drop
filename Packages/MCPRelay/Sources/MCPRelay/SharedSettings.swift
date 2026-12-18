import Foundation

/// The server's settings that Lightsmith and its helper share through their app group
/// (docs/CLAUDE-MCP-PLAN.md): Lightsmith writes them, the sandboxed helper reads them on each
/// request, so Claude Desktop's config holds no token and a new token works at once.
///
/// The group's id comes from each one's Info.plist (`LightsmithAppGroup`, set from the team in
/// project.yml), so both name the same group however they're signed.
public enum SharedSettings {
    public static let groupInfoKey = "LightsmithAppGroup"
    public static let portKey = "claude.mcp.port"
    public static let tokenKey = "claude.mcp.token"
    public static let enabledKey = "claude.mcp.enabled"

    /// The app group named in this program's Info.plist, if any.
    public static var groupID: String? {
        (Bundle.main.object(forInfoDictionaryKey: groupInfoKey) as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The group's shared preferences, or nil without a group.
    public static var defaults: UserDefaults? { groupID.flatMap(UserDefaults.init(suiteName:)) }

    /// What the group holds now, or nil without a group: read afresh each time, so a token made
    /// anew in Lightsmith works at once.
    public static var current: Values? { defaults.map(read(from:)) }

    /// What's shared now: Lightsmith's port, its token, and whether the server is on.
    public struct Values: Equatable, Sendable {
        public var port: Int?
        public var token: String?
        public var enabled: Bool

        public init(port: Int?, token: String?, enabled: Bool) {
            self.port = port
            self.token = token
            self.enabled = enabled
        }
    }

    public static func read(from defaults: UserDefaults) -> Values {
        let port = defaults.integer(forKey: portKey)
        let token = defaults.string(forKey: tokenKey)
        return Values(port: (1...65535).contains(port) ? port : nil, token: token?.isEmpty == false ? token : nil,
                      enabled: defaults.bool(forKey: enabledKey))
    }
}
