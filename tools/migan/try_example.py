import sys, numpy as np, coremltools as ct
from PIL import Image
img_p, mask_p, model_p, out_p = sys.argv[1:5]
img = Image.open(img_p).convert("RGB").resize((512,512), Image.BICUBIC)
m = np.array(Image.open(mask_p).convert("L").resize((512,512), Image.NEAREST))
keep = (m < 128).astype(np.float32)  # repo object masks: white = object to fill
x = np.asarray(img, np.float32).transpose(2,0,1)[None]/255
mm = ct.models.MLModel(model_p, compute_units=ct.ComputeUnit.CPU_AND_GPU)
y = mm.predict({"image": x, "mask": keep[None,None]})["filled"][0].transpose(1,2,0)
holed = np.asarray(img, np.float32)/255 * keep[...,None]
Image.fromarray((np.concatenate([holed, y], 1).clip(0,1)*255).astype(np.uint8)).save(out_p)
print("hole fraction", 1-keep.mean())
