# Lightsmith

Lightsmith (formerly Keepers; code name Fuji Drop: the iPhone target, the kit module and the bundle IDs keep that name) is an iPhone app that pulls a day's shots off a Fujifilm X-T1 over USB-C, groups them into
moments, suggests the best frame in each, lets you compare and pick, and saves the picks to
Apple Photos as RAW+JPEG. Background and API research: [docs/leverage-research.md](docs/leverage-research.md).

## Layout

| Path | What |
| --- | --- |
| `project.yml` | XcodeGen spec (source of truth for the Xcode project) |
| `Apps/Spike` | **X-T1 Spike** app: runs the four risk checks on a real camera |
| `Apps/FujiDrop` | Main app: your Library of keepers (no camera needed), and the camera's card (or RAFs picked on the phone) for moments, compare and save, behind a Library \| Camera switch |
| `Packages/FujiDropKit` | Shared code: ImageCaptureCore session, PTP helpers, RAF/JPEG pairing, moment grouping, Photos saving, HDR bracket merge (LibRaw, vendored in `Sources/CLibRaw`) |
| `Config/Signing.xcconfig` | Team / bundle ID; override in `Config/Local.xcconfig` |
| `tools/icon` | The app icon (light, dark, tinted) as generated SVG; `tools/icon/render.sh` rewrites the asset catalog PNGs |

## Setup

Needs Xcode 26+ and an iPhone on iOS 26+.

```sh
brew install xcodegen
cat > Config/Local.xcconfig <<'EOF'
DEVELOPMENT_TEAM = YOURTEAMID
BUNDLE_ID_PREFIX = com.yourname
EOF
xcodegen generate
open FujiDrop.xcodeproj
```

Run the package's unit tests (pure logic, runs on the Mac):

```sh
cd Packages/FujiDropKit && swift test
```

That takes about half a minute. The film probes on the sample RAFs in `samples/` (decode and
exposure gates, stock contact sheets into `build/stock-sheets/`) take minutes, so they run only
when asked:

```sh
FUJIDROP_SAMPLES=1 swift test --filter 'FilmPathProbeTests|FilmLightProbeTests|StockSheetTests'
```

## Running the spike

1. On the X-T1: set the USB mode to **MTP(PTP)**
   (not PC SHOOT AUTO/FIXED, which are for tethered shooting).
   Set image quality to **FINE+RAW** and take a few shots, including a short burst.
2. Build the **FujiDropSpike** scheme to your iPhone (camera access doesn't work in the Simulator).
3. Plug the camera in with a USB-C cable, turn it on, tap **Connect to camera**, and allow access.
4. Work down the sections:
   - **1. Connect:** passes when the catalog loads with files. An empty list is a known iOS issue
     with some bodies; note it in the report.
   - **2. Thumbnail size:** fetches the last 12 thumbnails plus one RAF thumbnail and reports
     pixel sizes. Long-press one to view at 100%. Also try "Download in-camera JPEG" to time the
     fallback.
   - **3. RAW+JPEG to Photos:** downloads the selected pair, saves it as one asset, and lists the
     resources Photos stored. Pass = `photo` + `alternatePhoto`. Check Photos shows a RAW+JPEG badge.
   - **4. Clock over PTP:** sends GetDeviceInfo, then reads DateTime (0x5011). If iOS refuses
     pass-through, that answers the question. "Set" writes the phone's time to the camera, after
     asking first.
   - **5. RAW rendering (editor):** select a RAW shot in section 2, then analyze it (about 15 s).
     Checks whether Apple's RAW pipeline is good enough for an in-app editor: DR mode (from the
     Fuji MakerNote) vs brightness against the camera's JPEG, highlight headroom (0 vs −2 EV),
     lens correction on/off, 100% crops (Apple, Apple without noise reduction, LibRaw), and live
     preview speed. Tap a comparison to flip between versions. The look questions are answered
     from a Mac run (`docs/spike-findings.md`); on the phone it's mainly for timings and memory.
     To run the same check on the Mac against RAFs on disk:
     `cd tools/rawprobe && swift run -c release rawprobe <output dir> <RAF>...`
   - **6. Library folder** (no camera needed): checks a Files folder can hold the Lightsmith
     library ([docs/KEEPERS-LIBRARY-PLAN.md](docs/KEEPERS-LIBRARY-PLAN.md), spikes 1, 2 and 6).
     Pick a folder in Google Drive, then repeat with iCloud Drive. Everything goes in a
     `Keepers Probe` subfolder.
     - *Write a 34 MB original* and watch the log until it says uploaded; again with the
       provider's app closed.
     - From the Mac, copy a real RAF into `Keepers Probe`, then swipe it here → **Read** to time
       the download. **Evict** (iCloud only) makes a file download again.
     - Two devices: on the Mac, run `tools/folder-probe/mac-probe.sh once|race|order|scan <folder>`
       (instructions at the top of the script) while **Watch for changes** runs on the phone.
       For `race`, tap *Write shared record 10× fast* at the same moment, then *Scan for
       conflicts* on both.
     - *Make 2,000 .keepers folders*, let them sync, then *Time listing them*.
     - Quit and relaunch (and reboot once): the folder should come back by itself. Try airplane
       mode once.
   - **7. Google Drive direct** (no camera needed): checks Lightsmith can use Google Drive through
     its API instead of Files ([docs/KEEPERS-LIBRARY-PLAN.md](docs/KEEPERS-LIBRARY-PLAN.md),
     spike 8). Everything goes in a `Keepers Probe` folder in My Drive.
     - One-time setup at console.cloud.google.com: make a project, enable the **Google Drive
       API**, set up the OAuth consent screen (External, add yourself as a test user, add the
       `drive.file` scope), then create an **OAuth client ID** of type **iOS** with bundle ID
       `<your prefix>.fujidrop.spike` (`com.example.fujidrop.spike` with the default prefix).
       Paste the client ID into the section and sign in.
     - *Upload a 34 MB original*, then leave the app and lock the phone. The log says when it
       finished and whether the app was in the background.
     - *Cancel transfer* partway, then *Resume*. Once, force-quit mid-upload, reopen, *Resume*.
     - *Write 1,000 small records*, then *Time listing records*.
     - *Mark change feed*, *Write 100 small records*, *Check for changes*.
     - *Download newest original*.
     - Open the app again after 8 days: if the token refresh fails, the OAuth app has to be
       published rather than left in testing.
5. Tap **Copy report** and paste it back into the Claude Code session.

If check 1 fails outright, the fallback is an SD card reader through the Files picker; the rest
of the plan is unchanged.

## Build checks

Every push runs `.github/workflows/build.yml` on a GitHub macOS runner: generates the
project, runs the FujiDropKit unit tests, and builds both apps for iOS (unsigned).

## Not verified yet

Everything compiles, but nothing has run against a real camera. Runtime questions the spike
should answer:

- Whether iOS allows `requestSendPTPCommand` at all (it may fail with not-authorized)
- The order of the two `Data` values in its completion (the code detects the response container either way)
- Whether ImageCaptureCore rewrites the PTP transaction ID or uses ours
- iOS 27 `originalResourceChoice` is left as a TODO in `PhotoSaver` until checked against the SDK
