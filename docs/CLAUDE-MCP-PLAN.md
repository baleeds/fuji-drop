# Claude on the Mac: Lightsmith as an MCP server

Claude Desktop or Claude Code on the same Mac reads the photo open in Lightsmith's editor through
the Model Context Protocol: what's open, its sliders, the picture at a size Claude picks, and the
histogram as numbers. Step 1 (this prototype) is read-only. Claude proposes slider changes, and
the owner makes them.

## How it connects

```
Claude Code ──HTTP──┐
Claude Desktop ─stdio→ mcp-remote ─HTTP─┤→ 127.0.0.1:47811/mcp → MacEditorModel.toolSnapshot
```

- **In the app, not beside it.** The server runs inside Lightsmith (`ClaudeConnection`), so Claude
  sees exactly what the owner sees: the photo open, its edit and its engine.
- **Off by default.** Settings › Claude turns it on, shows its status, and copies the commands
  that connect Claude Code (`claude mcp add --transport http …`) and Claude Desktop (an
  `mcpServers` entry running `npx mcp-remote …`).
- **Only this Mac, with a token.** It listens on 127.0.0.1 only. Every request needs
  `Authorization: Bearer <token>`. A request with an `Origin` other than localhost (a web page)
  is refused, so a website can't reach it through DNS rebinding. A new token can be made in
  Settings. The sandbox needed `com.apple.security.network.server`.
- **Transport.** MCP's Streamable HTTP, the minimal form: POST `/mcp` with one JSON-RPC message,
  answered with JSON (no event streams, no sessions). One request per connection.

## Code

| Where | What |
| --- | --- |
| `LightsmithKit/MCP/MCPServer.swift` | JSON-RPC: `initialize`, `ping`, `tools/list`, `tools/call`. A tool's failure is a result with `isError`, which Claude reads |
| `LightsmithKit/MCP/MCPHTTP.swift` | HTTP parsing, the gateway (path, token, origin), the loopback `NWListener` |
| `LightsmithKit/MCP/EditControls.swift` | The whole-frame sliders as Claude sees them, the histogram summary, JPEG scaling |
| `LightsmithKit/MCP/JSONValue.swift` | Any JSON value |
| `Apps/LightsmithMac/Claude/ClaudeTools.swift` | The four tools |
| `Apps/LightsmithMac/Claude/ClaudeConnection.swift` | Starting and stopping the server; Settings › Claude |
| `Tests/…/MCPServerTests.swift` | Protocol, HTTP, gateway and helper tests |

## The tools (step 1, read-only)

| Tool | Gives |
| --- | --- |
| `get_photo` | Name, finished size, stock, white balance, crop, masks, people, and the sliders moved from where this photo starts |
| `list_controls` | Each whole-frame slider: value, start (Reset's value), range, unit and what it does; by section, or changed only |
| `render` | A JPEG fitted to `long_edge` (128–2048), the whole picture or a `region` (0–1, top-left origin), the edit or `before` |
| `get_scopes` | Histogram numbers for the whole picture or a region: per channel mean, percentiles, clipping; luma in 16 bins |

**Rendering.** A whole picture no larger than the preview comes from the preview decode, which
the editor already holds, so the RAW isn't read again. A region, or anything larger, is rendered
from the full RAW through `renderDetail`, as the zoomed view is. The model scales down images
over about 1,500 px, so detail comes from regions, not bigger renders.

**Not yet.** Masks, colour ranges, curves and per-person Portrait values aren't in the controls.

## Known limits of the prototype

- `render` with a region shares the zoomed view's held decode (`ZoomedRender`). A region at
  another scale can replace it, so the owner's next zoom may read the RAW again.
- The token is kept in the app's defaults (inside its sandbox container), not the Keychain.
- Claude Desktop needs Node.js for `mcp-remote`. A small stdio helper bundled in the app
  (`Contents/Helpers/lightsmith-mcp`) would remove that.

## Next steps

1. **Preview:** `preview_changes`, which renders a set of slider values without applying them.
2. **Propose:** `propose_plan`, which shows the values in the editor with Apply and Dismiss.
3. **Apply:** `apply_changes`, which applies them as one undo step on the kit's `EditHistory`,
   marked as Claude's.
