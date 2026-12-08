"""MEMatte ViT-S (real-world checkpoint) for inference at one fixed size, without detectron2.

The same layers and weight names as MEMatte's `modeling` (https://github.com/linyiheng123/MEMatte),
rewritten so the graph is static for Core ML:

- The absolute position embedding is resized once, for the fixed size, not in the graph.
- MEMatte's routed blocks (2, 5, 8, 11) send the tokens the router keeps (its score for "keep"
  over "skip") through global attention among themselves and the rest through a light conv block
  (LTRM). How many it keeps depends on the picture, which a static graph can't follow, so here
  each routed block takes a fixed number of tokens, the `keep` with the highest margin, and masks
  out as keys the ones among them the router didn't keep; their outputs stay the light block's.
  That equals MEMatte's own inference whenever the router keeps no more than `keep` tokens, and
  past that it is MEMatte's own fallback (`max_number_token`: the top margins).
- The decoder runs in MEMatte's 512 px tiles with 64 px of context each way (`patch_inference`),
  unrolled: over the whole picture at once its full-size layers took about 2 GB on the GPU.

Input: RGB 0…1 and a trimap 0 (sure out), 0.5 (unsure), 1 (sure in), both at the fixed size,
which must be a multiple of 32 (the decoder halves it three times, the ViT's patches are 16).
Output: alpha 0…1 at that size. The caller keeps the sure parts sure.
"""
import math

import torch
import torch.nn as nn
import torch.nn.functional as F

EMBED, HEADS, DEPTH, WINDOW = 384, 6, 12, 14
WINDOWED = {0, 1, 3, 4, 6, 7, 9, 10}
ROUTED = [2, 5, 8, 11]  # with a residual conv block each
CHUNK = 1024  # queries per attention chunk in a routed block
MEAN = (0.485, 0.456, 0.406)
STD = (58.395 / 255, 57.120 / 255, 57.375 / 255)


class ChannelNorm(nn.Module):
    """detectron2's LayerNorm over channels of an NCHW tensor."""

    def __init__(self, c, eps=1e-6):
        super().__init__()
        self.weight, self.bias, self.eps = nn.Parameter(torch.ones(c)), nn.Parameter(torch.zeros(c)), eps

    def forward(self, x):
        u = x.mean(1, keepdim=True)
        s = (x - u).pow(2).mean(1, keepdim=True)
        return self.weight[:, None, None] * ((x - u) / torch.sqrt(s + self.eps)) + self.bias[:, None, None]


class Residual(nn.Module):
    def __init__(self, c):
        super().__init__()
        self.conv1, self.norm1 = nn.Conv2d(c, c // 2, 1, bias=False), ChannelNorm(c // 2)
        self.conv2, self.norm2 = nn.Conv2d(c // 2, c // 2, 3, padding=1, bias=False), ChannelNorm(c // 2)
        self.conv3, self.norm3 = nn.Conv2d(c // 2, c, 1, bias=False), ChannelNorm(c)

    def forward(self, x):
        y = F.gelu(self.norm1(self.conv1(x)))
        y = F.gelu(self.norm2(self.conv2(y)))
        return x + self.norm3(self.conv3(y))


class ECA(nn.Module):
    def __init__(self, c):
        super().__init__()
        k = int(abs(math.log2(c) / 2 + 0.5)); k = k if k % 2 else k + 1
        self.conv = nn.Conv1d(1, 1, k, padding=(k - 1) // 2, bias=False)

    def forward(self, x):  # NCHW
        y = x.mean((2, 3), keepdim=True)
        y = self.conv(y.squeeze(-1).transpose(-1, -2)).transpose(-1, -2).unsqueeze(-1)
        return x * torch.sigmoid(y)


class LTRM(nn.Module):
    def __init__(self, c, e=2, k=5):
        super().__init__()
        self.fc1 = nn.Linear(c, c * e)
        self.dwconv = nn.Conv2d(c * e, c * e, k, groups=c * e, padding=k // 2)
        self.fc2 = nn.Linear(c * e, c)
        self.eca = ECA(c)

    def forward(self, x):  # NHWC
        x = F.gelu(self.fc1(x))
        x = F.gelu(self.dwconv(x.permute(0, 3, 1, 2)).permute(0, 2, 3, 1))
        x = self.fc2(x)
        return x + self.eca(x.permute(0, 3, 1, 2)).permute(0, 2, 3, 1)


class Mlp(nn.Module):
    def __init__(self, c):
        super().__init__()
        self.fc1, self.fc2 = nn.Linear(c, c * 4), nn.Linear(c * 4, c)

    def forward(self, x):
        return self.fc2(F.gelu(self.fc1(x)))


def rel_pos(size, table):
    """MEMatte's get_rel_pos for equal query and key sizes, as a lookup (no resize needed)."""
    assert table.shape[0] == 2 * size - 1
    coords = torch.arange(size)[:, None] - torch.arange(size)[None, :] + (size - 1)
    return table[coords]


class Attention(nn.Module):
    def __init__(self, c, rel):
        super().__init__()
        self.qkv, self.proj = nn.Linear(c, c * 3), nn.Linear(c, c)
        self.scale = (c // HEADS) ** -0.5
        if rel:
            self.rel_pos_h = nn.Parameter(torch.zeros(2 * WINDOW - 1, c // HEADS))
            self.rel_pos_w = nn.Parameter(torch.zeros(2 * WINDOW - 1, c // HEADS))

    def windowed(self, x):
        """x: (windows, 14, 14, C), with decomposed relative positions."""
        B, H, W, C = x.shape
        N = H * W
        qkv = self.qkv(x).reshape(B, N, 3, HEADS, -1).permute(2, 0, 3, 1, 4)
        q, k, v = qkv.reshape(3, B * HEADS, N, -1).unbind(0)
        attn = (q * self.scale) @ k.transpose(-2, -1)
        Rh, Rw = rel_pos(H, self.rel_pos_h), rel_pos(W, self.rel_pos_w)
        r_q = q.reshape(B * HEADS, H, W, -1)
        rel_h = torch.einsum("bhwc,hkc->bhwk", r_q, Rh)
        rel_w = torch.einsum("bhwc,wkc->bhwk", r_q, Rw)
        attn = (attn.view(B * HEADS, H, W, H, W) + rel_h[:, :, :, :, None] + rel_w[:, :, :, None, :]).view(B * HEADS, N, N)
        x = (attn.softmax(-1) @ v).view(B, HEADS, H, W, -1).permute(0, 2, 3, 1, 4).reshape(B, H, W, -1)
        return self.proj(x)

    def among(self, x, mask):
        """x: (1, K, C) gathered tokens; mask: (1, 1, 1, K) additive, 0 for kept keys, large negative
        for the rest."""
        B, N, C = x.shape
        q, k, v = self.qkv(x).reshape(B, N, 3, HEADS, -1).permute(2, 0, 3, 1, 4).unbind(0)
        # In chunks of queries: all at once, the scores alone are heads × N × N (1.26 GB at fp16
        # for 10240 tokens); a chunk's are heads × CHUNK × N.
        x = torch.cat([F.scaled_dot_product_attention(q[:, :, i:i + CHUNK], k, v, attn_mask=mask, scale=self.scale)
                       for i in range(0, N, CHUNK)], 2)
        return self.proj(x.transpose(1, 2).reshape(B, N, C))


class Router(nn.Module):
    def __init__(self, c):
        super().__init__()
        self.in_conv = nn.Sequential(nn.LayerNorm(c), nn.Linear(c, c), nn.GELU())
        self.out_conv = nn.Sequential(nn.Linear(c, c // 2), nn.GELU(), nn.Linear(c // 2, c // 4), nn.GELU(),
                                      nn.Linear(c // 4, 2), nn.LogSoftmax(-1))

    def forward(self, x):  # (1, N, C)
        x = self.in_conv(x)
        C = x.shape[-1]
        g = x[:, :, C // 2:].mean(1, keepdim=True)
        return self.out_conv(torch.cat([x[:, :, :C // 2], g.expand(-1, x.shape[1], -1)], -1))


class Block(nn.Module):
    def __init__(self, i):
        super().__init__()
        self.windowed = i in WINDOWED
        self.norm1, self.norm2 = nn.LayerNorm(EMBED, eps=1e-6), nn.LayerNorm(EMBED, eps=1e-6)
        self.attn = Attention(EMBED, rel=self.windowed)
        self.mlp = Mlp(EMBED)
        if i in ROUTED:
            self.efficient_block = LTRM(EMBED)
            self.residual = Residual(EMBED)

    def window_attention(self, x):
        B, H, W, C = x.shape
        y = self.norm1(x)
        ph, pw = (WINDOW - H % WINDOW) % WINDOW, (WINDOW - W % WINDOW) % WINDOW
        y = F.pad(y, (0, 0, 0, pw, 0, ph))
        Hp, Wp = H + ph, W + pw
        y = y.view(B, Hp // WINDOW, WINDOW, Wp // WINDOW, WINDOW, C).permute(0, 1, 3, 2, 4, 5).reshape(-1, WINDOW, WINDOW, C)
        y = self.attn.windowed(y)
        y = y.view(B, Hp // WINDOW, Wp // WINDOW, WINDOW, WINDOW, C).permute(0, 1, 3, 2, 4, 5).reshape(B, Hp, Wp, C)
        return y[:, :H, :W, :]

    def routed_attention(self, x, router, keep):
        """MEMatte's inference for a routed block, with `keep` tokens at most (see the module doc)."""
        B, H, W, C = x.shape
        flat = x.reshape(H * W, C)
        score = router(flat[None])[0]
        margin = score[:, 0] - score[:, 1]
        top, idx = torch.topk(margin, keep)
        kept = (top > 0).to(x.dtype)
        light = self.efficient_block(x).reshape(H * W, C)
        chosen = flat.index_select(0, idx)[None]
        mask = ((1 - kept) * -1e4).reshape(1, 1, 1, keep)
        slow = self.attn.among(self.norm1(chosen), mask)[0]
        k = kept[:, None]
        merged = slow * k + light.index_select(0, idx) * (1 - k)
        out = light.scatter(0, idx[:, None].expand(-1, C), merged)
        return out.reshape(B, H, W, C)

    def forward(self, x, router=None, keep=None):
        if self.windowed:
            x = x + self.window_attention(x)
        else:
            x = x + self.routed_attention(x, router, keep)
        x = x + self.mlp(self.norm2(x))
        if hasattr(self, "residual"):
            x = self.residual(x.permute(0, 3, 1, 2)).permute(0, 2, 3, 1)
        return x


class PatchEmbed(nn.Module):
    def __init__(self):
        super().__init__()
        self.proj = nn.Conv2d(4, EMBED, 16, 16)

    def forward(self, x):
        return self.proj(x).permute(0, 2, 3, 1)


class Backbone(nn.Module):
    def __init__(self):
        super().__init__()
        self.patch_embed = PatchEmbed()
        self.pos_embed = nn.Parameter(torch.zeros(1, 197, EMBED))
        self.blocks = nn.ModuleList(Block(i) for i in range(DEPTH))
        self.routers = nn.ModuleList(Router(EMBED) for _ in ROUTED)


class ConvBN(nn.Module):
    def __init__(self, i, o, stride):
        super().__init__()
        self.conv, self.bn = nn.Conv2d(i, o, 3, stride, 1, bias=False), nn.BatchNorm2d(o)

    def forward(self, x):
        return F.relu(self.bn(self.conv(x)))


class Fusion(nn.Module):
    def __init__(self, i, o):
        super().__init__()
        self.conv = ConvBN(i, o, 1)

    def forward(self, x, d):
        return self.conv(torch.cat([d, F.interpolate(x, scale_factor=2.0, mode="bilinear", align_corners=False)], 1))


class ConvStream(nn.Module):
    def __init__(self):
        super().__init__()
        self.convs = nn.ModuleList([ConvBN(4, 48, 2), ConvBN(48, 96, 2), ConvBN(96, 192, 2)])


class Head(nn.Module):
    def __init__(self):
        super().__init__()
        self.matting_convs = nn.Sequential(nn.Conv2d(32, 16, 3, 1, 1), nn.BatchNorm2d(16), nn.ReLU(), nn.Conv2d(16, 1, 1))


class Decoder(nn.Module):
    def __init__(self):
        super().__init__()
        self.convstream = ConvStream()
        self.fusion_blks = nn.ModuleList([Fusion(384 + 192, 256), Fusion(256 + 96, 128), Fusion(128 + 48, 64), Fusion(64 + 4, 32)])
        self.matting_head = Head()

    def forward(self, features, images):
        d = [images]
        for c in self.convstream.convs:
            d.append(c(d[-1]))
        for i, f in enumerate(self.fusion_blks):
            features = f(features, d[3 - i])
        return torch.sigmoid(self.matting_head.matting_convs(features))


class SubjectMatte(nn.Module):
    """MEMatte at a fixed (height, width); `keep` tokens per routed block (see the module doc)."""

    def __init__(self, height, width, keep):
        super().__init__()
        assert height % 32 == 0 and width % 32 == 0
        self.backbone, self.decoder = Backbone(), Decoder()
        self.size, self.keep = (height, width), list(keep)
        self.register_buffer("mean", torch.tensor(MEAN).view(1, 3, 1, 1), persistent=False)
        self.register_buffer("std", torch.tensor(STD).view(1, 3, 1, 1), persistent=False)

    def load(self, path):
        sd = torch.load(path, map_location="cpu", weights_only=False)
        sd = {k: v for k, v in sd.get("model", sd).items() if not k.startswith("teacher")}
        missing, unexpected = self.load_state_dict(sd, strict=False)
        missing = [k for k in missing if k not in ("mean", "std")]
        assert not missing and not unexpected, (missing, unexpected)
        # The position embedding, resized once for the fixed size (MEMatte's get_abs_pos, bicubic).
        h, w = self.size[0] // 16, self.size[1] // 16
        pos = self.backbone.pos_embed.data[:, 1:].reshape(1, 14, 14, -1).permute(0, 3, 1, 2)
        pos = F.interpolate(pos, size=(h, w), mode="bicubic", align_corners=False).permute(0, 2, 3, 1)
        self.register_buffer("pos", pos.contiguous(), persistent=False)
        return self.eval()

    def forward(self, image, trimap):
        x = torch.cat([(image - self.mean) / self.std, trimap], 1)
        t = self.backbone.patch_embed(x) + self.pos
        r = 0
        for i, blk in enumerate(self.backbone.blocks):
            if i in ROUTED:
                t = blk(t, self.backbone.routers[r], self.keep[r]); r += 1
            else:
                t = blk(t)
        return self.tiled(t.permute(0, 3, 1, 2), x)

    def tiled(self, features, x, P=512, O=64):
        """MEMatte's `patch_inference`: the decoder per P px tile with O px of context each way,
        over the picture padded to whole tiles, each tile's middle kept."""
        H, W = x.shape[2:]
        ph, pw = (-H) % P, (-W) % P
        x = F.pad(x, (0, pw, 0, ph))
        features = F.pad(features, (0, pw // 16, 0, ph // 16))
        Hp, Wp = H + ph, W + pw
        rows = []
        for i in range(Hp // P):
            top, bottom = max(i * P - O, 0), min(i * P + P + O, Hp)
            cols = []
            for j in range(Wp // P):
                left, right = max(j * P - O, 0), min(j * P + P + O, Wp)
                out = self.decoder(features[:, :, top // 16:bottom // 16, left // 16:right // 16], x[:, :, top:bottom, left:right])
                cols.append(out[:, :, i * P - top:i * P - top + P, j * P - left:j * P - left + P])
            rows.append(torch.cat(cols, 3))
        return torch.cat(rows, 2)[:, :, :H, :W]
