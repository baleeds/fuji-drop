# Lens Blur prototype

`contact_sheet.py` is step 1 of `docs/BOKEH-PLAN.md`: one photo and its subject matte in, a contact
sheet out (`build/bokeh/NAME-sheet.jpg`) with the plan's steps added one at a time, left to right.
Rows: the whole frame, the head's edge, the brightest part of the background.

```sh
pip install numpy scipy pillow rawpy          # rawpy only for RAFs
python3 tools/bokeh/contact_sheet.py PHOTO MATTE [--strength 1]
```

- PHOTO: a RAF (linear from LibRaw, with headroom) or a JPEG/PNG (decoded from sRGB).
- MATTE: the subject's alpha, white = subject, any size (the app's Subject matte, or any matting
  tool's).
- `--lama lama_fp32.onnx` (plus `pip install onnxruntime`) also writes `NAME-fill.jpg`: v1 against
  v1 with LaMa filling behind the subject, at twice the strength. The 512 px ONNX export is
  `Carve/LaMa-ONNX` on Hugging Face (`lama_fp32.onnx`).

Takes about 20 s a photo on a laptop CPU at the reference size (1500 px); speed here says nothing
about the app's.

## Smoothing (the plan since Dec 10)

    python3 tools/bokeh/smooth_sheet.py PHOTO MATTE [--strength 1] [--out build/bokeh] [--name N]

The bokeh already in a photo smoothed, the added blur following the blur already there (the
defocus map, column 2). Uses `contact_sheet.py`'s loading and layout (run from any directory;
it imports it from beside itself). About 40 s per photo on CPU.
