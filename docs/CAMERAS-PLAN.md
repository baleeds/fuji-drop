# Cameras: one pattern for N camera systems (Dec 9, 2026)

**Status: agreed and built Dec 9, 2026; not yet checked over USB with the D5200 or D7200, and the Nikons not yet calibrated.** Keepers was built for the X-T1, and its Fujifilm
assumptions are spread through the code as type checks (`FujiCamera`, `isRAF`, `.raf`
extension tests). Adding Nikon (D5200, D7200) that way would add a second branch at each of
those places, and a third for the next make. This plan replaces those checks with adapters:
each make, body and sensor supplies the behaviour it knows, and call sites ask for a
capability, never a camera type.

## Two axes

1. **Container: how to read the file.** Chosen by sniffing the first bytes, before the camera
   is known. A container owns the extensions it claims, finding the embedded preview, and
   making the preview's metadata usable.
   - **RAF** (every Fujifilm): one fixed header (`RAFHeader`).
   - **TIFF-based** (NEF; also DNG, ARW, CR2): IFDs (`TIFFRAWHeader`).
   - Later, if needed: **CR3** (ISO-BMFF).
2. **Camera profile: what made it.** Resolved from the make and model the file reports. It owns
   everything else (below).

The two vary independently: a new Sony body needs no container code (ARW is TIFF-based), and a
new container needs no camera code.

## The profile: make → body → sensor

Each layer supplies what it knows. A lookup falls through **body → sensor → make → generic**,
so a body overrides only what's special about it.

| Layer | Owns |
| --- | --- |
| **Make** | Name normalisation ("NIKON D7200", "D7200" and "NIKON CORPORATION" are one camera); USB connect steps; maker-note reader (Fujifilm: film simulation and DR; Nikon later: Picture Control, Active D-Lighting); display name |
| **Sensor** | Sensor pattern (X-Trans or Bayer), which decides DNG saves and Merge (the LibRaw path); resolution (memory, merge warnings); noise curve and the detail ISO points; base ISO |
| **Body** | Its sensor; Apple-profile calibration (starting exposure, black offset, noise rows), per body because Apple's colour and black-level profile is per model |
| **Generic** | An unknown camera: Apple's own noise defaults, no LibRaw paths, no calibration offset |

Call sites ask `profile.linearProcessing != nil`, `profile.rendering.startExposure`,
`profile.noise(iso:)`, never `if make == .nikon`.

### Shape

```swift
protocol RAWContainer {            // RAF, TIFF-based (NEF/DNG/ARW…), later CR3
    static var extensions: Set<String> { get }
    static func claims(_ head: Data) -> Bool
    static func readHeader(head: Data, read: Reader) async throws -> ContainerHeader  // preview location + identity + EXIF
}

struct CameraProfile: Sendable {   // resolved once per file
    let identity: CameraIdentity   // normalised make + model
    let make: Make
    let body: Body?
    let sensor: Sensor?
    // capabilities, each falling through body → sensor → make → generic
    var linearProcessing: LinearProcessing? { … }   // X-Trans LibRaw path, or nil
    var rendering: RenderCalibration { … }
    func noise(iso: Double) -> EditSettings.Noise { … }
    var connectSteps: [String] { … }
}

enum Cameras { static func profile(make: String?, model: String?) -> CameraProfile }  // the registry
```

### Decisions

- **Per shot, not per session.** A profile is resolved for each file from the make and model it
  reports (the container header, or the preview's EXIF). A folder can mix X-T1 and D7200 shots,
  and a files session has no device (`cameraID` is "Phone"). The USB device name is used only
  on the Connect screen, before any file is read. The editor and library resolve from the
  original file the same way.
- **Swift tables in the kit, not JSON.** Makes, bodies and sensors are compile-checked and sit
  beside the tests that measure them.
- **Calibration lives on the profile.** Fujifilm's starting exposure (+1.13, read from
  `standard.stock`'s constant) is on the Fujifilm make, so every RAF starts as today; a body
  that measures differently overrides it (agreed Dec 9, 2026). The black offset stays in
  `standard.stock` until a body has a measured value of its own.
- **The X-T1 is unchanged.** Same starting exposure, noise, gates and output, checked by the
  existing tests plus fall-through tests.

## What moves

| Today | Becomes |
| --- | --- |
| `Camera/FujiCamera.swift` (sensor and high-resolution lists, model parsing) | Sensor and Body tables; the Fujifilm make's name normalisation |
| `ShotSource.isRAF`, `CullingModel.canMerge`, the DNG gate in `CullingModel+Picks.swift`, `CullingModel.fujiCamera` | `profile.linearProcessing` |
| `FujiMakerNote(raf:)` in `CameraInfo.swift:61`, `EditRenderer.swift:92` (DR stops) and `LinearOutput.swift:42` | `make.makerNotes`, returning a `MakerNotes` value (film simulation, DR stops) |
| `RAWHeader` enum over `RAFHeader` / `TIFFRAWHeader`; `ShotPairing.rawExtensions` | Two `RAWContainer`s in a registry; pairing takes its extensions from it |
| `NoiseTuning.appleDefault` and rows; `EditDetail` `cleanISO` / `noisyISO` | `profile.noise(iso:)`; the sensor's detail points |
| `standard.stock` `exposureConstant` / `blackOffset` (`StockLibrary.startExposure`, `EditRenderer.Source.filmBaseExposure`) | `profile.rendering` |
| Connect-sheet steps (`ImportView.swift`, `ImportScreen.swift`); `LibraryPhotoInfo.kindText` | The make's connect steps and display name |
| `LocalFiles.rawExtensions` (lists DNG, ARW, CR2, CR3, ORF, RW2 for `preferred` and `isRAW`) | The container registry, as pairing |
| `CameraInfo.filmSimulation` / `dynamicRange` (Fujifilm only, stored in each keeper's record), `LibraryPhotoInfo.swift:77-78` | The make's `MakerNotes`; Nikon adds Picture Control and Active D-Lighting |
| `MomentViewer.swift:751` merge warning (`fujiCamera.isHighResolution`, `.model`) | The sensor's resolution, for the group's frames |
| `TuningView` (`camera: FujiCamera`; "Save RAW as", "Also keep RAF files") | Profiles of the session's shots |
| `PhotoSaver.swift:62` fallback type `com.fuji.raw-image`; `DNGWriter.swift:114` default make `FUJIFILM` | The container's type; the profile's make |
| X-T1 sizes: `FullResolutionCache` budget (~64 MB a frame), `RenderProfile.longEdges` (4896), `ReferenceDecode` (2448), `RAWRenderer` timings | The sensor's resolution where a size or budget depends on it; comments otherwise |
| User-facing RAF / Fujifilm / X-T1 text: `ImportView.swift` (265, 288, 292, 453, 474, 488), `ImportScreen.swift` (30, 44, 45, 73, 150), `CullView.swift` (161–166), `LibraryViews.swift:207`, `CullingModel.swift:427`, `TuningView.swift` (53, 57, 141–152) | "RAW", and the make's wording where a step differs |
| Log lines naming RAF or Fujifilm: `CameraSession.swift` (91, 365), `CullingModel.swift` (425, 437), `CullingModel+DayCopy.swift:82`, `CullingModel+Previews.swift` (36, 345, 350) | "RAW" |

### Stays as is

- **Code name:** the bundle IDs and `fujidrop.keepers.edit` keep the old code name (targets,
  module, queue labels and `LIGHTSMITH_*` environment variables were renamed Dec 13).
- **Stored values:** `SaveFormat.raf` ("raf" in picks and `CullingStore`), `Original.Kind.raf`.
- **The X-Trans pipeline** (`XTransDecoder`, `XTransImage`, `FrameMerger`, `HDRMerger`,
  `ColorCleanup`, `LinearRenderer`'s curve choice, `DNGConverter`): reached only through
  `profile.linearProcessing`.
- **`AppLibrary.migrate`:** keepers saved to Photos before the library, all RAFs.
- **Sample names in comments** (DSCF3806 and others): measurement references.
- **The Spike app:** an X-T1 test bench; its camera section reads NEFs through `RAWHeader`.
- **Already camera-neutral,** checked: `Brightness`, `SceneModelInput` (meters each frame to a
  target; its −1…+4 stop range covers a NEF's ~0), `MomentGrouper`, `PhotoEditor.rawResource`.

## Measured so far (Dec 9, 2026, on this Mac)

- **Samples:** `samples/DSC_0089.NEF`, `DSC_0424.NEF` (D5200, ISO 1000), `DSC_6278.NEF`
  (D7200, ISO 6400), `DSC_6353.NEF` (D7200, ISO 100). No separate camera JPEGs.
- **Apple's decoder** (`CIRAWFilter.supportedCameraModels`) lists both bodies. On the four
  NEFs, against the X-T1 samples (DSCF1700, DSCF2977):

  | | NEFs | X-T1 RAFs |
  | --- | --- | --- |
  | Baseline exposure | −0.10 to +0.40 | −0.70 |
  | Local tone map default | 0 | 0 |
  | Lens correction supported | no | no |
  | Luminance NR / sharpness default | 0.48 / 1.0 (D5200, ISO 1000, both); 0.10 / 0.5 (D7200, ISO 6400); 0 / 0.9 (D7200, ISO 100) | 0 / 0.9 |

- **Vendored LibRaw 0.22.2** lists both bodies.
- **NEF layout** (both bodies): IFD0 holds a 160 × 120 thumbnail, make, model, orientation, the
  Exif IFD (near the start) and three SubIFDs about 190–240 KB in: a 6000 × 4000 JPEG
  (0.9–2.5 MB), the raw data, and a 1620 × 1080 JPEG (0.7–0.9 MB). The MakerNote holds a
  570 × 375 preview. None of the JPEGs carries EXIF or orientation.
- **X-T1 RAF preview:** 1920 × 1280, about 0.8 MB.
- **Nikon maker notes** (unencrypted tags 0x0022, 0x0023): all four samples shot with Active
  D-Lighting Auto, Picture Control Standard.
- **Starting exposure** (`FilmPathProbeTests.testStartingExposureMatchesCameraJPEG`, one file
  at a time through `LIGHTSMITH_TEST_RAF`, Classic stock): the exposure whose bright half matches
  the embedded camera JPEG was +0.16 (DSC_0089), −0.04 (DSC_0424), −0.10 (DSC_6278), −0.02
  (DSC_6353); DSCF1700.RAF +1.08 for comparison. So the X-T1's +1.13 opens these NEFs
  0.97–1.23 EV brighter than the camera's JPEG.

## Built before this plan (Dec 9, 2026)

NEF import without the profile layer; this plan reshapes it:

- `TIFFRAWHeader` (Camera/): finds the preview in about two reads after the 256-byte head
  (picks the smallest JPEG ≥ 200 KB: the 1620 px one) and writes an EXIF block into it
  (orientation, make, model, exposure, capture time) without touching the image data.
- `RAWHeader`: RAF or TIFF, used by the camera path (`CameraSession.embeddedPreview`) and the
  files path (`LocalFiles.embeddedPreview(of:)`).
- `ShotPairing` takes NEF; `RawCache` keeps each file's extension; DNG saves and Merge only for
  RAFs; `Original.Kind.nef`.
- Tests: `TIFFRAWHeaderTests` (built TIFFs, both byte orders; the sample NEFs).

## Decided Dec 9, 2026 (were open)

- **Containers claim extensions only with a make.** Pairing takes RAF and NEF. DNG, ARW and
  CR2 are claimed when a body of that make is added, with its profile and sample tests
  (`TIFFRAWHeader` finds previews only through JPEGInterchangeFormat, 0x201/0x202, as NEFs
  store them; CR2 and DNG store theirs differently).
- **Nikon maker notes: Picture Control and Active D-Lighting, for Info only.** Shown as film
  simulation and DR are for Fujifilm. Neither changes the render until calibration shows
  Active D-Lighting needs an exposure correction.
- **Generic starting exposure 0** (Apple's own brightness: Core Image's linear decode, its
  baseline exposure included). The X-T1 keeps +1.13 on its body entry. The D5200 and D7200
  get no body entries until about ten more frames each justify them, ideally some with
  Active D-Lighting off.

## Decided Dec 9, 2026 (second pass)

- **Auto's fitted rules stay camera-neutral** (`AutoAdjust` meter, `AutoBackground`,
  `AutoHighlights`, `AutoRegions`, `AutoSky`, `AutoWindowBalance`, `EditDetail`'s hair share).
  They were fitted on the owner's X-T1 edits after the starting exposure; the profile's job is
  a correct start. Checked on NEFs once the owner has edited a few; not refitted from a handful
  of Nikon frames.
- **Folders the owner sees are renamed:** Documents/RAF → Documents/RAW on the phone, "Kept
  RAF" → "Kept RAW" on the Mac, each moved once at launch. The hidden cache folder
  (`Caches/RAF`) keeps its name.
- **Maker-note settings are one labelled list in `CameraInfo`** that each make fills
  (("Film simulation", "Classic Chrome"), ("Picture Control", "Standard")); Info shows the
  list. Records with the old `filmSimulation` / `dynamicRange` fields still read.
- **Mixed sessions:** Settings shows "Save RAW as DNG" when any shot in the session supports
  it, noting that other cameras save their original RAW.
