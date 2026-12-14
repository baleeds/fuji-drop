"""CI probe (macOS only): does the shipped model load and match PyTorch?

Loads and runs each function of the shipped model, on the CPU and on all compute units, each in
its own process (a crash in Core ML kills only that process), and prints one result line per
run, with parity against PyTorch on the test fixture. (Until Dec 2026 a `--variants` mode also
converted SegFormer variants to find what Core ML accepts: see git history.)
"""
import json, os, subprocess, sys, time
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "../.."))
FIXTURE = os.path.join(ROOT, "Packages/LightsmithKit/Tests/LightsmithKitTests/Fixtures/scene-landscape.jpg")
REFERENCE = FIXTURE.replace(".jpg", ".reference.json")
SHIPPED = os.path.join(ROOT, "Packages/LightsmithKit/Sources/LightsmithKit/Resources/SceneMasksModel.mlpackage")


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


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "--run":
        return run(sys.argv[2], sys.argv[3], sys.argv[4] if len(sys.argv) > 4 else None)
    for function in ("landscape", "portrait", "square"):
        for compute in ("cpu", "all"):
            r = subprocess.run([sys.executable, __file__, "--run", SHIPPED, compute, function],
                               capture_output=True, text=True, timeout=600)
            last = (r.stdout.strip().splitlines() or [""])[-1]
            err = (r.stderr.strip().splitlines() or [""])[-1][:300]
            print(f"PROBE shipped/{function} [{compute}]: exit {r.returncode} {last} {err if r.returncode else ''}", flush=True)


if __name__ == "__main__":
    main()
