"""CI probe (macOS only): does the shipped model load and match PyTorch? `--variants` also
converts alternative settings (enumerated vs fixed shapes, fp32, ...) to find what Core ML accepts.

Converts variants of the scene model, then loads and runs each in its own process (a crash in
Core ML kills only that process) and prints one result line per variant, plus parity with
PyTorch on the test fixture.
"""
import json, os, subprocess, sys, tempfile, time
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "../.."))
FIXTURE = os.path.join(ROOT, "Packages/FujiDropKit/Tests/FujiDropKitTests/Fixtures/scene-landscape.jpg")
REFERENCE = FIXTURE.replace(".jpg", ".reference.json")
SHIPPED = os.path.join(ROOT, "Packages/FujiDropKit/Sources/FujiDropKit/Resources/SceneMasksModel.mlpackage")


def run(path, compute, function=None):
    import coremltools as ct
    from PIL import Image
    units = {"cpu": ct.ComputeUnit.CPU_ONLY, "all": ct.ComputeUnit.ALL}[compute]
    kw = {"function_name": function} if function else {}
    m = ct.models.MLModel(path, compute_units=units, **kw)
    spec = m.get_spec().description
    spec_in = ([f for f in spec.functions if f.name == function][0] if function else spec).input[0]
    it = spec_in.type.imageType
    img = Image.open(FIXTURE).convert("RGB").resize((it.width or 768, it.height or 512))
    if spec_in.type.WhichOneof("Type") == "imageType":
        inp = img
    else:
        inp = np.asarray(img, np.float32).transpose(2, 0, 1)[None].copy()
    y = m.predict({spec_in.name: inp})
    out = np.asarray(list(y.values())[0])[0]
    ref = json.load(open(REFERENCE))
    lab = np.where(out.max(0) > 1 - out.sum(0), out.argmax(0), -1)
    agree = float((lab == np.array(ref["argmax"])).mean()) if lab.shape == np.array(ref["argmax"]).shape else -1
    t0 = time.time()
    for _ in range(5):
        m.predict({spec_in.name: inp})
    print(json.dumps({"ms": round((time.time() - t0) / 5 * 1000), "shape": list(out.shape), "sky": round(float(out[0].mean()), 3),
                      "ref_sky": round(ref["coverage"]["sky"], 3), "agree": round(agree, 4)}))


def build(variant, out):
    import torch, coremltools as ct
    sys.path.insert(0, HERE)
    import convert
    from scene_model import load, SceneMasks
    convert._interpolate_by_scale()
    model = load(variant.get("attn", "eager"))
    if variant.get("logits_only"):
        seg = model.segformer
        class Logits(torch.nn.Module):
            def __init__(s): super().__init__(); s.m = model
            def forward(s, rgb):
                x = (rgb - s.m.mean) / s.m.std
                return seg(pixel_values=x).logits
        model = Logits().eval()
    traced = torch.jit.trace(model, torch.rand(1, 3, 512, 768) * 255, check_trace=False)
    shapes = [(1, 3, 512, 768), (1, 3, 768, 512), (1, 3, 512, 512)]
    shape = ct.EnumeratedShapes(shapes=shapes, default=shapes[0]) if variant.get("enumerated") else shapes[0]
    if variant.get("tensor_input"):
        inp = ct.TensorType(name="image", shape=shape)
    else:
        inp = ct.ImageType(name="image", shape=shape, color_layout=ct.colorlayout.RGB)
    ml = ct.convert(traced, inputs=[inp], outputs=[ct.TensorType(name="masks", dtype=np.float32)],
                    minimum_deployment_target=variant.get("target", ct.target.iOS18),
                    compute_precision=variant.get("precision", ct.precision.FLOAT16),
                    skip_model_load=True)
    ml.save(out)


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "--run":
        return run(sys.argv[2], sys.argv[3], sys.argv[4] if len(sys.argv) > 4 else None)
    if "--variants" not in sys.argv:
        # Default: the shipped multifunction model, each function, CPU and all units.
        for function in ("landscape", "portrait", "square"):
            for compute in ("cpu", "all"):
                r = subprocess.run([sys.executable, __file__, "--run", SHIPPED, compute, function],
                                   capture_output=True, text=True, timeout=600)
                last = (r.stdout.strip().splitlines() or [""])[-1]
                err = (r.stderr.strip().splitlines() or [""])[-1][:300]
                print(f"PROBE shipped/{function} [{compute}]: exit {r.returncode} {last} {err if r.returncode else ''}", flush=True)
        return
    print("PROBE start", flush=True)
    import coremltools as ct
    print("PROBE coremltools", ct.__version__, flush=True)
    variants = {
        "enum-image-fp16-sdpa (first shipped)": {"enumerated": True, "attn": "sdpa"},
        "fixed-image-fp16-sdpa-iOS16": {"attn": "sdpa", "target": ct.target.iOS16},
        "enum-image-fp16 (eager attention)": {"enumerated": True},
        "fixed-image-fp16": {},
        "enum-image-fp32": {"enumerated": True, "precision": ct.precision.FLOAT32},
        "enum-tensor-fp16": {"enumerated": True, "tensor_input": True},
        "fixed-image-fp16-logits-only": {"logits_only": True},
        "fixed-image-fp16-iOS16": {"target": ct.target.iOS16},
    }
    tmp = tempfile.mkdtemp()
    paths = {"shipped .mlpackage": SHIPPED}
    for name, v in variants.items():
        p = os.path.join(tmp, name.split(" ")[0] + ".mlpackage")
        try:
            print(f"PROBE building {name}", flush=True)
            build(v, p); paths[name] = p
        except Exception as e:
            print(f"PROBE {name}: convert failed: {e!r}"[:400], flush=True)
    for name, p in paths.items():
        for compute in ("cpu", "all"):
            r = subprocess.run([sys.executable, __file__, "--run", p, compute], capture_output=True, text=True, timeout=600)
            last = (r.stdout.strip().splitlines() or [""])[-1]
            err = (r.stderr.strip().splitlines() or [""])[-1][:300]
            print(f"PROBE {name} [{compute}]: exit {r.returncode} {last} {err if r.returncode else ''}", flush=True)


if __name__ == "__main__":
    main()
