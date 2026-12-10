# Depth spike

Dec 10, 2026. Question: can a monocular depth model give Lens Blur a better map of where to blur
than the defocus map (`docs/BOKEH-PLAN.md`), on the phone, at what size and cost?

Why: the owner tried Show Blur Map on DSCF2808 (a couple and two dogs by a lake). The defocus map
put blue blotches on the people's sweaters and the dogs' fur, and patches across the water and
trees: it reads blur from edges, so soft texture reads as defocus and flat areas are filled from
whatever readings are near.

Model: Depth Anything V2 Small, Apple's Core ML conversions (Apache-2.0). Setup and how to run:
`tools/depth/README.md`.

## Size and speed

| Variant | Size | Depth against F16 (mean, 99th pct., 3 RAFs) |
|---|---|---|
| F16 | 48 MB | — |
| F16INT8 | 24 MB | 0.2–0.5 %, 0.8–1.6 % |
| F16P6 | 18 MB | 0.7–2.1 %, 3.1–5.5 % (up to 0.48 at people's edges on DSCF1660) |

iPhone 16, 518 × 392, median of 20 (`tools/depth/bench/iphone16-*.txt`):

| Variant | Neural Engine | GPU | CPU | Footprint added (Neural Engine) |
|---|---|---|---|---|
| F16 | 25.2 ms | 85 ms | 57–65 ms | 88–90 MB |
| F16INT8 | 24.5 ms | 334–341 ms | 64–80 ms | 35–39 MB |
| F16P6 | 22.5 ms | 83–86 ms | 60–70 ms | 36–39 MB |

- Loading on the Neural Engine: 3.7–8.8 s at the first launch after installing, 79–115 ms at the
  second. First prediction 31–39 ms.
- M2 Max, Neural Engine: 22–25 ms; first load 4–10 s.

## On nine RAFs

`DepthSpikeProbeTests` on 2821, 0765, 2828, 4887, 3478, 0934, 1660, 0003, 4489 (contact sheets in
`build/depth-spike`, not committed). The blur map from depth there is a first try: the distance
in depth from the Subject's median, times a scale from the defocus map (its median σ per unit of
depth, outside the subject, where the depth is well away).

- The depth separates every subject from what's behind it, with clean outlines (hair, the dogs,
  Santa's chair, a child's arms), and falls off smoothly into water, trees, walls and sky.
- Sweaters, fur and faces are one depth: none of the defocus map's blotches.
- The scale from the defocus map varies 0.7–19 px of σ per unit of depth (DSCF4887, a pool with
  little blur: 0.7; DSCF4489, a campfire in a forest: 19). Not yet checked against the photos' real blur.
- Things in front of the subject (the campfire's rocks on DSCF4489, the ground at the feet) are as
  far in depth as things behind, so they get blur too.
- Mean difference between the two maps outside the subject: 0.03–0.10 of the map's range.

## Edges

The depth is 518 × 392: about 3 × stretched at 1500 px, 9.5 × at full size. Stretched plainly at
1500 px (DSCF2821's shoulder, DSCF1660's beard and hat), its outlines sit where the photo's do,
with small stair-steps. Laid over the guide along its edges instead (`EditRenderer.upsample`, the
masks' default sigmas; `DEPTH_EDGES=1`), the outlines come out softer and no closer to the hair or
beard. Neither follows hair; the Subject's matte does.

## Not measured

- The scale: whether the defocus map's readings set it well enough, or the RAF's aperture and focal
  length should.
- A render with the depth-based map (only the maps are compared).
- Portrait photos are turned to landscape and stretched to 518 × 392, as the model card's
  evaluation stretches 4:3: not compared with other ways to fit them.
