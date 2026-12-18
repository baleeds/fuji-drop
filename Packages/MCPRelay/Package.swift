// swift-tools-version: 6.2
import PackageDescription

// The relay between Claude Desktop (MCP over stdio) and Lightsmith's MCP server (HTTP on this
// Mac), for the helper bundled in the Mac app (Apps/LightsmithMCP, docs/CLAUDE-MCP-PLAN.md).
// Apart from LightsmithKit so the helper stays a small Foundation-only binary.
let package = Package(
    name: "MCPRelay",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "MCPRelay", targets: ["MCPRelay"]),
    ],
    targets: [
        .target(name: "MCPRelay"),
        .testTarget(name: "MCPRelayTests", dependencies: ["MCPRelay"]),
    ]
)
