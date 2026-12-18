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
- **Off by default.** Settings › Claude turns it on, shows its status, copies the command that
  connects Claude Code (`claude mcp add --transport http …`), and installs Lightsmith in Claude
  Desktop as an extension (below). A hand-written `mcpServers` entry naming the helper still works.
- **Claude Desktop extension.** "Add to Claude Desktop" writes an MCP Bundle (`Lightsmith.mcpb`,
  manifest 0.3: a zip of `manifest.json`, a copy of the helper as a `binary` server, and the app
  icon) and opens it with Claude Desktop, which shows its Install dialog. The helper keeps its
  signature, embedded Info.plist and app group, so it still reads the port and token from
  Lightsmith: the bundle holds no secret and needs no settings, and moving Lightsmith doesn't
  break it. "Save Extension…" writes the same file wherever the owner picks. The zip is made in
  Swift (`ZipWriter`: stored files, Unix modes, fixed dates), so the helper stays executable.
- **The bundled helper.** Claude Desktop only starts local servers as programs it talks to over
  stdin and stdout. `lightsmith-mcp` (target `LightsmithMCP`, logic in `Packages/MCPRelay`) is
  that program: it POSTs each line to Lightsmith's server and writes the answer back as one line.
  It needs only Foundation, so it stays small and installs nothing. If Lightsmith isn't running,
  the server is off, or the token is out of date, each request gets a JSON-RPC error saying what
  to do, and the helper keeps running, so Claude works again as soon as Lightsmith is open.
- **The helper is sandboxed, and shares an app group with Lightsmith.** It has its own sandbox
  (`app-sandbox`, `network.client`, the group), not `inherit`: Claude Desktop starts it, and a
  tool with `inherit` and no sandboxed parent is killed. Its Info.plist is built into the binary
  (`CREATE_INFOPLIST_SECTION_IN_BINARY`), giving it the bundle id its container needs.
  Lightsmith writes the port, token and on/off to the group's preferences (`SharedSettings`), and
  the helper reads them on each request. So Claude Desktop's config holds no token, and a new
  token or port works without touching it. The group is
  `$(TeamIdentifierPrefix)$(BUNDLE_ID_PREFIX).lightsmith` (`Config/Signing.xcconfig`):
  team-prefixed, so no provisioning profile is needed outside the Mac App Store. `--port`,
  `--token` or `LIGHTSMITH_MCP_*` still override it, for an unsigned build that has no group.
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
| `Packages/MCPRelay` | The helper's relay: command line, stdio framing, errors, and the settings shared through the app group; the extension bundle and its zip writer (own package, with tests) |
| `Apps/LightsmithMCP/main.swift` | The helper: reads stdin, relays, writes stdout |
| `Tests/…/MCPServerTests.swift` | Protocol, HTTP, gateway and helper tests |

## The tools

| Tool | Gives |
| --- | --- |
| `get_photo` | Name, finished size, stock, white balance, crop, masks, people, and the sliders moved from where this photo starts |
| `list_controls` | Each whole-frame slider: value, start (Reset's value), range, unit and what it does; by section (paste's groups: Light, Color, Look, Detail, Geometry, Faces; Face Enhance's sliders from `PortraitControl.faceControls`), or changed only |
| `render` | A JPEG fitted to `long_edge` (128–2048), the whole picture or a `region` (0–1, top-left origin), the edit or `before` |
| `get_scopes` | Histogram numbers for the whole picture or a region: per channel mean, percentiles, clipping; luma in 16 bins |
| `propose_plan` | Slider changes (as `preview_changes` takes them) and a reason, shown to the owner: the photo shows them, marked as Claude's proposal, and the panel lists each slider's from → to. The owner applies all of it (one undo step, kind `.claude`) or dismisses it. Returns once shown; `get_photo`'s `lastProposal` says later: open, applied, dismissed or closed. Not marked read-only, so Claude Desktop asks before it's used |
| `preview_changes` | The picture (whole or a region, as `render`) with sliders set to values Claude picks, by name from `list_controls`, each kept to its range; optionally the result's histogram numbers. The edit isn't touched, and the text says each slider's from → to |

**Rendering.** A whole picture no larger than the preview comes from the preview decode, which
the editor already holds, so the RAW isn't read again. A region, or anything larger, is rendered
from the full RAW through `renderDetail`, as the zoomed view is. The model scales down images
over about 1,500 px, so detail comes from regions, not bigger renders.

**Not yet.** Masks, colour ranges, curves and per-person Portrait values aren't in the controls.

## Privacy

The server is on this Mac only, but Claude runs at Anthropic: every picture and number a tool
returns goes into the conversation and is kept as the owner's Claude privacy settings say, not
Lightsmith's. So the owner sees, and decides, what Claude reads (`ClaudeAccess.swift`):

- **Said plainly.** Settings › Claude says what Claude can see, that it's sent to Anthropic, and
  links to Claude's privacy settings.
- **Asked for each photo.** With "Ask for each photo" (the default), the first read of a photo
  puts a question over the editor, and the tool waits up to 45 seconds for an answer. Unanswered,
  it tells Claude to ask the owner in the conversation and try again; the question stays up, so
  that try goes through once they allow it. Going to another photo takes the question down. A
  refused photo fails at once, with no question, until the owner allows it from the badge.
  Answers are kept in memory only: they last until Lightsmith quits or Claude is turned off.
  "Don't ask" lets Claude see any photo open.
- **Seen as it happens.** Once Claude has come to a photo since Lightsmith opened (read it,
  asked for it, or been answered for it), a badge at the editor's bottom left says what it last
  read ("Claude viewed: Close-up, 30% × 30% of the picture, 768 px · 10:41"), and is outlined for
  a few seconds after each read. Before that there's no badge. A refused photo keeps its badge
  ("Claude can't see this photo"). Clicking it lists this photo's reads, with Stop Sharing This
  Photo (or Let Claude See This Photo) and Turn Off Claude.
- **Logged.** Every read, shared, refused or unanswered, goes in a log in Settings › Claude: time,
  photo, what. The last 300 are kept in Lightsmith's own preferences (not the app group's, so the
  helper can't read them), and Clear Log empties it.

Each tool asks through one gate in `ClaudeTools.all`, before it reads anything, so a tool added
later is covered as long as it reads through the same snapshot.

Not done yet: a limit on render size and close-ups, leaving out file and variant names, turning
off when Lightsmith quits, photos marked never to share, and the token in the Keychain.

## Known limits of the prototype

- `render` with a region shares the zoomed view's held decode (`ZoomedRender`). A region at
  another scale can replace it, so the owner's next zoom may read the RAW again.
- The token is kept in the app group's preferences, not the Keychain. Inside the sandbox only
  Lightsmith and the helper can read it, but any unsandboxed program running as the same user can.
- "Add to Claude Desktop" writes the bundle to Lightsmith's own temporary folder (inside its
  sandbox container) and asks Claude Desktop to open it. Whether macOS lets Claude Desktop read it
  from there without asking ("access data from other apps") needs checking on a Mac; if it asks,
  or fails, "Save Extension…" is the way round, and the bundle should move somewhere shared.
- An extension made by one build carries that build's helper: after updating Lightsmith, adding
  it again picks up a new helper. (Claude Desktop's own extension updates aren't used.)
- Claude Desktop is found by its bundle id (`com.anthropic.claudefordesktop`) or by what opens
  `.mcpb` files.
- A hand-written entry names this copy of Lightsmith: moving the app means setting it up again.
  The extension doesn't have this problem.
- The sandbox and app group can only be checked in a signed build: CI builds unsigned, where
  entitlements aren't applied and there's no group. In such a build the helper finds no token
  and says so; pass `--token` to try it.
- Whether Mac App Store review accepts a bundled helper that another app starts is untested
  (guideline 2.4.5 asks apps to be self-contained). Its App Store group id would need the
  `group.` form and a provisioning profile.

## Next steps

1. **Done: Preview.** `preview_changes` renders a set of slider values without applying them
   (`EditControls.apply`: each control has a setter beside its getter; unknown names are refused
   before the owner is asked, values kept to the slider's range). Asked through the same gate as
   the other tools, logged as "Preview with N sliders moved".
2. **Done: Propose.** `propose_plan` (owner's decisions, Dec 18):
   - **Shown on the photo, and marked.** While a proposal is open the picture shows it, with an
     orange border (`ClaudeProposalMark`) and "Claude's proposal · not applied" among the
     editor's labels over it (`EditorCanvas.overlays`); the
     panel's Show Your Edit button (or Space, held) shows the edit as it is instead ("Your edit ·
     Claude's proposal is open"). `\` still shows the original.
   - **All or nothing.** Apply Claude's Changes (↵, the panel's large button) sets every change as one step marked as Claude's; Dismiss
     (Esc) none. The values are set on the edit as it is at that moment, so an Undo underneath
     still shows and applies what Claude asked for.
   - **Over the tabs, as Crop's tool mode** (`ClaudeProposalPanel` in the shared
     `OverTabsPanel`): Claude's reason, every change by section, then Dismiss and Apply. ↵ and
     Esc are the open mode's Done and Cancel (`confirmMode`, `cancelMode`); Crop, Remove and Auto
     wait meanwhile (`startTool` and `auto` refuse), and what's off under Crop is off under it too
     (`coversTabs`). A slider Claude names twice keeps its last value.
   - Going to another photo closes it; a new proposal replaces an open one. It can't open while
     the owner is in Crop, Remove, a selection or the Refinery.
   - Zoomed in, the sharp area is rendered for the proposal too, so it can be judged at 100 %.
3. **No Apply tool** (owner's decision, Dec 18): Claude never changes the edit itself. A
   proposal applied by the owner's own Apply is the only way Claude's changes reach a photo.
