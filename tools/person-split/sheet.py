"""Side-by-side sheets of out/'s pictures, for looking at quickly (not part of the page)."""
import sys, cv2, numpy as np
name, cols = sys.argv[1], sys.argv[2].split(",")
ims = []
for v in cols:
    im = cv2.imread(f"samples/{name}.jpg") if v == "orig" else cv2.imread(f"out/{name}-{v}.jpg")
    ims.append(cv2.resize(im, (700, int(im.shape[0] * 700 / im.shape[1]))))
rows = [np.hstack(ims[i:i + 2]) for i in range(0, len(ims), 2)]
cv2.imwrite(sys.argv[3], np.vstack(rows))
