# X-T1 spike findings

Tested Nov 26–27, 2026 on an iPhone 16 (iOS 27.2.1) with a Fujifilm X-T1 (USB mode **MTP(PTP)**, USB-C to micro-USB cable),
using the LightsmithSpike app. Answers the four "risks to test first" in [leverage-research.md](leverage-research.md).

| # | Question | Result |
| --- | --- | --- |
| 1 | ImageCaptureCore sees the X-T1 and lists its files | **Yes.** Contents access granted. 941-file card catalogued in under 1 s on a later connection; the first-ever connection was slow (likely first-time setup). |
| 2 | Previews over the cable are big enough to judge sharpness | **Thumbnails: no** (160×120, the EXIF thumbnail). In-camera JPEG download works but only exists when shooting FINE+RAW. **RAF embedded preview via partial reads: 1920×1280, avg 682 KB in 107 ms (~560 shots/min)** vs 31–32 MB for the whole RAF. Fine for grouping, eyes and gross blur; subtle focus differences are hard to see by eye (about 2.5× downscale from 4896×3264). |
| 3 | RAF + JPEG save to Photos as one paired asset | **Yes.** Shows as a single RAW+JPEG item in Photos. |
| 4 | Camera clock over PTP | **No.** iOS denies control authorization without ever prompting (reset → NotDetermined, re-request → Denied). PTP commands get no answer at all (GetDeviceInfo timed out after 15 s), even though the camera reports `ICCameraDeviceCanAcceptPTPCommands`. |

Camera capabilities reported: `ICCameraDeviceSupportsHEIF`, `ICCameraDeviceCanDeleteOneFile`,
`ICCameraDeviceCanAcceptPTPCommands`.

**Full RAF download:** 33.3 MB in 1.41 s (23.6 MB/s), near the X-T1's USB 2.0 ceiling. Fetching the
top 3 candidates of a moment for full-size comparison costs about 4 s.

**On-phone JPEG render (RAW-only shot):** `CIRAWFilter` → 4896×3264 sRGB JPEG, 3.1 MB, in 1.35 s.
With the 1.4 s RAF download, saving a RAW-only pick to Photos takes about 3 s end to end.

## Implications

- **Transfer:** ImageCaptureCore over USB is the day-1 path. No SD card reader fallback needed.
- **Scoring source:** the owner shoots RAW only, so in-camera JPEGs usually don't exist. Use the
  1920×1280 embedded RAF preview (partial read) for grouping and automatic ranking of every shot.
- **Close calls:** for the top 2–3 candidates in a moment, download the full RAF and compare true 100%
  crops (decoded with `CIRAWFilter`). The picked RAF is downloaded anyway for saving.
- **Saving RAW-only shots (decided):** render a full-resolution JPEG from the RAF on the phone
  (`RAWRenderer`, Apple's default RAW look, sRGB, RAF EXIF copied) and save it paired with the RAF.
  Uses the in-camera JPEG when one exists. Fuji film-simulation looks are not reproduced, which is
  fine: the owner edits from RAW (Capture One / Photos), so the JPEG is only a share fallback.
- **RAW is the editing base (iOS 27):** saving sets `originalResourceChoice = .raw`. Confirmed in
  Photos: assets saved this way are labelled **RAW+JPEG**; without it they show **JPEG+RAW**
  (JPEG as original). Guarded by `#if compiler(>=6.4)` since CI runners only have the iOS 26.5 SDK.
- **Clock:** drop clock sync. To line photos up with iPhone locations, estimate the camera's offset
  instead (e.g. compare an X-T1 shot with an iPhone shot of the same moment).
- **Catalog speed:** show files as they arrive rather than waiting for the full catalog. Re-measure
  a cold connection (new shots, camera power-cycled).
- **ImageCaptureCore callbacks can fire more than once** (seen with `resetControlAuthorization`).
  Every callback goes through a resume-once helper with a timeout.

## Main app feedback

- **Moment grouping defaults confirmed** on the owner's own days: burst gap 3 s, split above Δ 0.6,
  join gap 180 s, join below Δ 0.3 (Vision feature print, current revision). No change needed.

## Check 5: Apple's RAW pipeline for an in-app editor (Nov 28, 2026, on the Mac)

Run with `tools/rawprobe` (the spike's `RAWProbe.swift` on macOS) against the owner's own RAFs in
`~/Pictures`, not on the phone. Core Image's RAW decoder is the same on both, so looks, metadata
and support flags carry over; **timings and memory do not** and still need the phone.

- **Fuji MakerNote parser: verified.** Parses all 1,316 X-T1 RAFs on the Mac. Manual DR is
  DynamicRangeSetting (0x1402) = 1 with DevelopmentDynamicRange (0x1403) = 100/200/400; DR Auto
  is 0x1402 = 0, no 0x1403, AutoDynamicRange (0x140B) = 200. DR400 only appears at ISO ≥ 800.
- **Apple ignores the DR mode.** Median-luminance gap, camera JPEG vs Apple's default, 25–26
  shots per mode:

  | Mode | Gap (sd) | Over DR100 |
  |---|---|---|
  | DR100 | +1.29 EV (0.29) | n/a |
  | DR200 | +2.68 EV (0.41) | +1.39 |
  | DR400 | +4.33 EV (0.30) | +3.04 |

  Apple's default is ~1.3 EV darker than the camera JPEG even at DR100, and DR shots need more
  than the nominal 1/2 stops because the camera also lifts shadows. So don't add DR stops by hand:
  match brightness to the embedded JPEG, as `RAWRenderer.matchExposure` already does for saves.
- **Lens correction: not supported** for X-T1 files (`isLensCorrectionSupported` false, all four
  lenses). Distortion/vignetting would need our own correction; the XF primes are mild.
- **Highlights:** Apple clips at 1.0 by default; with `extendedDynamicRangeAmount = 1`, 0.3–0.9
  stops survive above white. On a shot with 5 % clipped, −2 EV brings back sky tone. Enough for
  a Highlights slider.
- **Decoder defaults for the X-T1:** luma NR 0, colour NR 0.5, sharpness 0.9, moiré 0.4–0.7,
  baselineExposure −0.70, no local tone map. Turning NR/sharpening off changes a 100 % crop by
  only 0.3–2/255, so "Apple with NR off" is close to Apple's default.
- **Demosaic:** at 100 % on own foliage (ISO 200), skin (ISO 500) and ISO 3200, Apple's default and
  LibRaw (Markesteijn + `ColorCleanup`, matched in brightness and colour) look about the same;
  Apple is slightly crisper, and no obvious worms showed at default settings. The earlier measured study
  (`HDR-PLAN.md`) still favours LibRaw + cleanup for detail and false colour. **For the editor:**
  live preview has to be `CIRAWFilter` (LibRaw decode is 3.1 s on the Mac); the saved render can
  come from either.
- **Preview speed (Mac, M-series):** 1290 px RAW re-decode per slider change 18–53 ms (draft mode
  no faster at this size); an exposure + highlight/shadow + vibrance chain on a cached decode
  1–4 ms. Suggests: decode once per exposure/WB change, run everything else on a cached decode.
  Re-measure on the iPhone.

**Owner's check on the phone (Nov 28, 2026):** Apple's default looks about 1 stop darker than the
camera JPEG; 100 % detail of Apple vs LibRaw is hard to tell apart ("comparable"). Agrees with the
Mac run. But LibRaw's colour rendering looks "a lot different" from Apple's. Measured on the Mac crops:
average Lab matches (the crop is matched to Apple's by design), yet per-pixel ΔE is 1–9, largest
in foliage against sky: Apple keeps sky gaps blue where LibRaw + ACES renders them near white, and
contrast and hues differ locally. It's a different colour science (Adobe matrix + ACES curve vs Apple), not a
cast. **Decision:** the editor renders its final with `CIRAWFilter` too, so the preview is the
final. LibRaw stays for DNG saves and HDR merges, whose JPEGs therefore look different from RAF
saves.

**Phone timings (iPhone 16, iOS 27.2.1, Release, Nov 28, 2026; DSCF3663 ISO 3200 and DSCF3657
ISO 1000, both DR100 indoors):**

| | iPhone 16 | Mac |
|---|---|---|
| 1290 px RAW re-decode per change | 45–50 ms | 18–53 ms |
| Same, draft mode | 47–57 ms (no faster) | same |
| Exposure + highlight/shadow + vibrance on a cached decode | 2–4 ms | 1–4 ms |
| 1920 px RAW render | 103–277 ms | 150–360 ms |
| Full-res 640 px crop | 8–34 ms | 4–243 ms |
| LibRaw decode + colour cleanup | 1.1–1.2 s + 0.7 s | 3.1 s + 0.4 s |

No crash or memory kill with LibRaw's full decode alongside CIRAWFilter. Brightness gap on these two
dim indoor shots was +1.8/+2.1 EV (above the Mac's DR100 average of +1.3).

**What it means for the editor:** re-decoding the RAW on every slider tick runs at ~20 fps, short of
live, and draft mode doesn't help. Everything else is effectively free on a cached decode. So keep
a screen-sized, linear, extended-range decode cached; drive every slider from it (exposure as a
linear gain, white balance as an approximate chromatic-adaptation matrix while dragging), and
re-decode with the real `exposure`/`neutralTemperature`/`neutralTint` when the finger lifts.

Probe fixes made from this run: crop rectangles now use the upright output size (portrait shots
got clipped, off-centre crops), brightness uses median luminance (log-average overstated the gap
by up to 2 EV because DR JPEGs lift shadows), and the 100 % crops gained a LibRaw variant.
