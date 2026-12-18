# Claude on the Mac: Lightsmith as an MCP server

Claude Desktop or Claude Code on the same Mac reads the photo open in Lightsmith's editor through
the Model Context Protocol: what's open, its sliders, the picture at a size Claude picks, and the
histogram as numbers. Step 1 (this prototype) is read-only. Claude proposes slider changes, and
the owner makes them.

## How it connects

```
Claude Code ───────────────────── HTTP ──┐
Claude Desktop ─ stdio → lightsmith-mcp ─ HTTP ──┴→ 127.0.0.1:47811/mcp → MacEditorModel.toolSnapshot
                 (Lightsmith.app/Contents/Helpers)
```

- **In the app, not beside it.** The server runs inside Lightsmith (`ClaudeConnection`), so Claude
  sees exactly what the owner sees: the photo open, its edit and its engine.
- **Off by default.** Settings › Claude turns it on, shows its status, and copies the commands
  that connect Claude Code (`claude mcp add --transport http …`) and Claude Desktop (an
  `mcpServers` entry that starts the bundled helper, with the port and token in its `env`).
- **The bundled helper.** Claude Desktop only starts local servers as programs it talks to over
  stdin and stdout. `lightsmith-mcp` (target `LightsmithMCP`, logic in `Packages/MCPRelay`) is
  that program: it POSTs each line to Lightsmith's server and writes the answer back as one line.
  It needs only Foundation, so it stays small and installs nothing. If Lightsmith isn't running,
  the server is off, or the token is out of date, each request gets a JSON-RPC error saying what
  to do, and the helper keeps running, so Claude works again as soon as Lightsmith is open.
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
| `Packages/MCPRelay` | The helper's relay: command line, stdio framing, errors (own package, with tests) |
| `Apps/LightsmithMCP/main.swift` | The helper: reads stdin, relays, writes stdout |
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
- Setting up Claude Desktop still means pasting a config entry. The next step is a Claude Desktop
  extension (`.mcpb`) that Settings › Claude makes and opens, so it installs in one click.
- The helper's config names this copy of Lightsmith: moving the app means setting it up again.
- The helper isn't sandboxed. That's fine for direct distribution; the Mac App Store would need
  it sandboxed with its own entitlements.

## Next steps

1. **Install in one click:** a `.mcpb` extension for Claude Desktop carrying the helper.
2. **Preview:** `preview_changes`, which renders a set of slider values without applying them.
3. **Propose:** `propose_plan`, which shows the values in the editor with Apply and Dismiss.
4. **Apply:** `apply_changes`, which applies them as one undo step on the kit's `EditHistory`,
   marked as Claude's.
