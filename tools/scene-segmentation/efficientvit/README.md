# EfficientViT (vendored, model code only)

From https://github.com/mit-han-lab/efficientvit at commit
`de7d7733cc0329f391b33f1f459271562ec27bd5` (Sep 5, 2025), Apache-2.0 (`LICENSE`).

Only what `efficientvit_seg_b2` needs to build: `models/efficientvit/{seg,backbone}.py`,
`models/nn/{act,norm,ops}.py`, `models/utils/{list,network}.py`. Changes: the package
`__init__.py` files import only these; `norm.py` drops the Triton RMS norm and `reset_bn`
(training only). `scene_model.py` patches the attention and upsampling at load time rather than
editing these files.
