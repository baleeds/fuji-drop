While you refactor the editor engine for bigger renders, please also shape it so the Mac app (branch `claude/mac-app`, `Apps/LightsmithMac`, Phase 3 of the desktop plan) can use the same engine. The Mac will edit library keepers one after another in a large window. Here is what it needs from the engine.

## 1. Move the render state into the kit, with no UIKit
Today the parts the Mac needs are private to `Apps/Lightsmith/EditorModel.swift`:
- `DecodeCache` (the held decode, the last two pictures, the analysis);
- the render loop (`requestRender`/`renderLoop`: newest settings win, one render at a time);
- `renderDetail` (the 100 % crop of the visible rect);
- `LatestGeneration`;
- the Stock thumbnails (`thumbnailLight` and `thumbnails`).

Please put these in `LightsmithKit` (`Editor/`) as a public, Sendable, platform-neutral API:
- Results are `CGImage`, never `UIImage`. The iPhone wraps them itself.
- The API doesn't depend on `AppLibrary`, `Haptics` or `UIApplication`.
- It builds for macOS 26 as well as iOS (`swift build` on the Mac must pass).

The rough shape:
- `render(settings, region, allowDecode/dragging, overlay, masks)` returns the picture, the scopes (vector and waveform traces) and the analysis.
- `renderDetail(visibleRect, scale)` returns the sharp crop.
- `thumbnailLight(longEdge)` for the look thumbnails.

## 2. Preview size set by the caller, not fixed
- The preview decode is tied to `EditAnalysis.decodeLongEdge` (1500 px). The Mac's photo area is 3000–5000 px on Retina, so the preview needs a long edge the caller sets (from the view's pixel size), and changing it must not re-decode more than needed.
- Please keep the analysis's measuring decode separate from the display decode. Auto and analysis results must not change when the preview size changes; they have to match the iPhone exactly.
- Zooming to 100 % should keep using a detail crop of the visible rect, rather than decoding the whole RAF at full size.

## 3. More than one photo at a time
The Mac pages ← → through a day and loads the next photo ahead (download, decode, prime its `PhotoReading`). Please:
- let several `Source`/decode/`PhotoReading` sets exist at once, each per photo, with a memory bound the caller sets (iPhone small, Mac about 1–2 GB), dropping the least recently used;
- make switching to a photo already loaded ahead render without decoding again.

## 4. Work in the background that gives way
Phase 4 runs `PhotoReading.prime` (faces, masks, scene classes, Auto) over a whole day in the background. Please:
- add a way for interactive renders to take priority, such as an "interactive render in flight" flag or a priority that background prime/analysis checks between pieces, so slider drags never wait behind background Vision or Core ML work;
- keep `VisionGate`'s limit settable per platform.

## 5. Results that can be saved to disk later
Phase 4 caches analysis on disk. Where it's cheap, please make these `Codable`, or easy to serialise:
- `EditAnalysis`;
- faces and face parts;
- scene classes;
- people, subject and scene masks (8-bit);
- the Auto solve.

Each needs a version or key covering the decode inputs (`sameDecode`) plus the model and OS version, like `SavedAnalysis`. Don't build the cache, just don't make it hard.

## 6. Editing a pure function of `EditSettings`
- Undo/redo on the Mac will be a stack of `EditSettings` snapshots, and batch paste (Phase 5) applies settings across many photos. So a render must depend only on (source, `EditSettings`, masks/analysis derived from them), with no hidden mutable state.
- Keep `EditSettings` `Equatable` and `Codable`.
- Keep `sameDecode(as:)` as the test for "needs a new decode".

## 7. Same output on iPhone and Mac
The same settings must give the same pixels, within rounding, on both. Please:
- avoid device- or GPU-specific branches and constants that change the look;
- keep render and export through the same path (`EditRenderer.render`/`finish`, `writeHEIC`/`writeJPEG`/`writeExport`, `RecipeRender`).

## 8. Keep these working (both apps use them)
- `EditRenderer.Source(url:)` and `scale(forLongEdge:)`;
- `decodedPoint`, `neutralWhiteBalance` (white-balance picker);
- `approximate`, `finishWithGuide` (drag without re-decode);
- `EditMasks`, `MaskTarget` overlay tint;
- `PhotoReading`, with its shared decode and lazily computed pieces;
- `AutoAdjust`/`AutoReport`;
- `CustomLooks` / `.cube` import;
- `RecipeRender` (library previews);
- `writeExport`.

## Not needed from you
The Mac UI, the iPhone's `EditorModel` UI glue (haptics, Photos saving, messages), library and autosave wiring, conflicts and undo. I'll do those on the Mac branch once the engine lands. Ideally the iPhone's `EditorModel` ends up a thin layer over the kit API, with its behaviour unchanged.
