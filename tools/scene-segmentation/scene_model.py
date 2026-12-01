"""EfficientViT-Seg B2 (ADE20K) wrapped to output the Masks tool's groups.

The wrapper takes RGB pixels in 0...255, normalizes them, runs EfficientViT-Seg, takes a softmax
over the 150 ADE20K classes, and sums the probabilities of each group. The result is a soft mask
per group at 1/8 of the input resolution. Anything not in a group is "everything else".

The model code is vendored in ./efficientvit (Apache-2.0, see efficientvit/LICENSE): only the
segmentation model, without the training, export and Triton code. The weights (Apache-2.0) come
from Hugging Face.
"""
import os
import sys

import torch
import torch.nn as nn
import torch.nn.functional as F

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

MODEL_REPO = "han-cai/efficientvit-seg"
MODEL_FILE = "efficientvit_seg_b2_ade20k.pt"
MODEL_ID = f"EfficientViT-Seg B2 (ADE20K), {MODEL_REPO}/{MODEL_FILE}"

# Group name -> ADE20K class ids (0-based; the class names are SegFormer's config.id2label).
# Groups are disjoint: each class's probability goes to one group at most.
GROUPS = {
    "sky": [2],
    "vegetation": [4, 9, 17, 29, 72],                # tree, grass, plant, field, palm
    "flower": [66],
    "water": [21, 26, 60, 104, 109, 113, 128],       # water, sea, river, fountain, pool, waterfall, lake
    "mountain": [16, 68],                            # mountain, hill
    "building": [1, 25, 48, 61, 79, 84],             # building, house, skyscraper, bridge, hovel, tower
    "wall": [0],
    "window": [8],                                   # windowpane
    # Natural ground (earth, rock, sand, dirt track, land) and made ground (floor, road,
    # sidewalk, path, stairs, runway, stairway, step).
    "ground": [13, 34, 46, 91, 94, 3, 6, 11, 52, 53, 54, 59, 121],
    # car, boat, bus, truck, airplane, van, ship, minibike, bicycle
    "vehicle": [20, 76, 80, 83, 90, 102, 103, 116, 127],
    "animal": [126],
    "person": [12],
}

MEAN = [0.485, 0.456, 0.406]
STD = [0.229, 0.224, 0.225]


def _fp16_safe_linear_attention(self, qkv):
    """LiteMLA's ReLU linear attention, rescaled for fp16.

    The output is (v kᵀ q)[:-1] / (v kᵀ q)[-1] (v padded with a row of ones). Two fp16 problems:
    - Overflow: unscaled, the sums over thousands of tokens overflow (NaN at 1152 px). Scaling k
      leaves the ratio unchanged, so k is scaled by 64/tokens: sums stay in the hundreds.
    - 0/0: where ReLU zeroes a token's q, numerator and denominator are exactly 0 and the model
      relies on eps = 1e-15, which is 0 in fp16. Every photo came out NaN on the iPhone. eps is
      1e-4 instead (a normal fp16 number); 99.98% of cells keep the same group."""
    B, _, H, W = qkv.shape
    qkv = torch.reshape(qkv, (B, -1, 3 * self.dim, H * W))
    q, k, v = qkv[:, :, 0:self.dim], qkv[:, :, self.dim:2 * self.dim], qkv[:, :, 2 * self.dim:]
    q = self.kernel_func(q)
    k = self.kernel_func(k) * (ATTENTION_SCALE / (H * W))
    v = F.pad(v, (0, 0, 0, 1), mode="constant", value=1)
    out = torch.matmul(torch.matmul(v, k.transpose(-1, -2)), q)
    out = out[:, :, :-1] / (out[:, :, -1:] + ATTENTION_EPS)
    return torch.reshape(out, (B, -1, H, W))


ATTENTION_SCALE = 64.0
ATTENTION_EPS = 1e-4


class SceneMasks(nn.Module):
    def __init__(self, net, num_classes=150):
        super().__init__()
        self.net = net
        m = torch.zeros(len(GROUPS), num_classes)
        for g, ids in enumerate(GROUPS.values()):
            m[g, ids] = 1
        assert (m.sum(0) <= 1).all(), "groups overlap"
        self.register_buffer("group_matrix", m)
        self.register_buffer("mean", torch.tensor(MEAN).view(1, 3, 1, 1) * 255)
        self.register_buffer("std", torch.tensor(STD).view(1, 3, 1, 1) * 255)

    def forward(self, rgb):  # rgb: [1, 3, H, W], 0...255
        logits = self.net((rgb - self.mean) / self.std)          # [1, 150, H/8, W/8]
        probs = torch.softmax(logits, dim=1)
        return torch.einsum("gc,bchw->bghw", self.group_matrix, probs)


def load(weights=None):
    """The wrapped model, ready for Core ML: fp16-safe attention, and the head's bicubic
    upsamples made bilinear (Core ML has no bicubic resize; the winning group changes in about
    1% of cells). `weights`: a local checkpoint, else downloaded from Hugging Face."""
    from efficientvit.models.efficientvit.seg import efficientvit_seg_b2
    from efficientvit.models.nn.ops import LiteMLA

    if weights is None:
        from huggingface_hub import hf_hub_download
        weights = hf_hub_download(MODEL_REPO, MODEL_FILE)
    net = efficientvit_seg_b2(dataset="ade20k")
    state = torch.load(weights, map_location="cpu")
    net.load_state_dict(state.get("state_dict", state))
    LiteMLA.relu_linear_att = _fp16_safe_linear_attention
    for module in net.modules():
        if getattr(module, "mode", None) == "bicubic":
            module.mode = "bilinear"
    return SceneMasks(net.eval()).eval()
