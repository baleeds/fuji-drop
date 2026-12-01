"""SegFormer-B0 (ADE20K) wrapped to output a few photo-editing mask groups.

The wrapper takes RGB pixels in 0...255, normalizes them, runs SegFormer, takes a softmax over
the 150 ADE20K classes, and sums the probabilities of each group. The result is a soft mask per
group at 1/4 of the input resolution. Anything not in a group is "everything else".
"""
import torch
import torch.nn as nn

MODEL_ID = "nvidia/segformer-b0-finetuned-ade-512-512"

# Group name -> ADE20K class ids (see the model's config.id2label).
GROUPS = {
    "sky": [2],
    "vegetation": [4, 9, 17, 29, 66, 72],            # tree, grass, plant, field, flower, palm
    "water": [21, 26, 60, 104, 109, 113, 128],       # water, sea, river, fountain, pool, waterfall, lake
    "mountain": [16, 68],                            # mountain, hill
    "building": [0, 1, 25, 48, 61, 79, 84],          # wall, building, house, skyscraper, bridge, hovel, tower
    # Natural ground (earth, rock, sand, dirt track, land) and made ground (floor, road,
    # sidewalk, path, stairs, runway, stairway, step).
    "ground": [13, 34, 46, 91, 94, 3, 6, 11, 52, 53, 54, 59, 121],
    "person": [12],
}

MEAN = [0.485, 0.456, 0.406]
STD = [0.229, 0.224, 0.225]


class SceneMasks(nn.Module):
    def __init__(self, segformer):
        super().__init__()
        self.segformer = segformer
        n = segformer.config.num_labels
        m = torch.zeros(len(GROUPS), n)
        for g, ids in enumerate(GROUPS.values()):
            m[g, ids] = 1
        self.register_buffer("group_matrix", m)
        self.register_buffer("mean", torch.tensor(MEAN).view(1, 3, 1, 1) * 255)
        self.register_buffer("std", torch.tensor(STD).view(1, 3, 1, 1) * 255)

    def forward(self, rgb):  # rgb: [1, 3, H, W], 0...255
        x = (rgb - self.mean) / self.std
        logits = self.segformer(pixel_values=x).logits          # [1, 150, H/4, W/4]
        probs = torch.softmax(logits, dim=1)
        return torch.einsum("gc,bchw->bghw", self.group_matrix, probs)


def load(attn_implementation="eager"):
    """Eager attention: with SDPA, coremltools (iOS 18 target) emits Core ML's
    scaled_dot_product_attention op, and that model crashed Core ML on load."""
    from transformers import SegformerForSemanticSegmentation
    seg = SegformerForSemanticSegmentation.from_pretrained(
        MODEL_ID, attn_implementation=attn_implementation).eval()
    return SceneMasks(seg).eval()
