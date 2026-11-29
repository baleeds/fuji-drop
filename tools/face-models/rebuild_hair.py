"""MediaPipe's hair segmenter rebuilt in PyTorch from the .tflite file (weights and layer options read
from the flatbuffer). MaxPoolingWithArgmax/MaxUnpooling become standard ops: unpooling puts each value
back where the pre-pool tensor held its 2×2 block's maximum."""
import numpy as np, torch, torch.nn.functional as F, tflite

import os
PATH = os.environ.get("HAIR_TFLITE", os.path.join(os.path.dirname(os.path.abspath(__file__)), ".cache", "hair_segmenter.tflite"))
buf = open(PATH, "rb").read()
M = tflite.Model.GetRootAsModel(buf, 0); G = M.Subgraphs(0)
DT = {tflite.TensorType.FLOAT32: np.float32, tflite.TensorType.FLOAT16: np.float16, tflite.TensorType.INT32: np.int32}

def opname(op):
    c = M.OperatorCodes(op.OpcodeIndex())
    return c.CustomCode().decode() if c.CustomCode() else tflite.utils.BUILTIN_OPCODE2NAME[max(c.BuiltinCode(), c.DeprecatedBuiltinCode())]
def tensor(i):
    t = G.Tensors(i); b = M.Buffers(t.Buffer()).DataAsNumpy()
    return torch.tensor(np.frombuffer(b.tobytes(), DT[t.Type()]).astype(np.float32).reshape(t.ShapeAsNumpy()))
def shape(i): return list(G.Tensors(i).ShapeAsNumpy())
def opts(op, cls):
    o = cls(); t = op.BuiltinOptions(); o.Init(t.Bytes, t.Pos); return o
def same_pad(n_in, n_out, k, s, d=1):
    k = (k - 1) * d + 1
    total = max((n_out - 1) * s + k - n_in, 0); return total // 2, total - total // 2

class Hair(torch.nn.Module):
    """NCHW, 4 channels (RGB 0…1 and the previous mask, 0 for a still) → 2-class logits, NCHW."""
    def __init__(s):
        super().__init__()
        s.steps = []
        params = torch.nn.ParameterList()
        for k in range(G.OperatorsLength()):
            op = G.Operators(k); n = opname(op)
            ins = [op.Inputs(i) for i in range(op.InputsLength())]; outs = [op.Outputs(i) for i in range(op.OutputsLength())]
            st = dict(name=n, ins=ins, outs=outs)
            if n in ("CONV_2D", "DEPTHWISE_CONV_2D"):
                o = opts(op, tflite.Conv2DOptions if n == "CONV_2D" else tflite.DepthwiseConv2DOptions)
                assert o.FusedActivationFunction() == 0, (k, n, o.FusedActivationFunction())
                w = tensor(ins[1])
                st["w"] = w.permute(0, 3, 1, 2) if n == "CONV_2D" else w.permute(3, 0, 1, 2)
                st["b"] = tensor(ins[2]) if len(ins) > 2 and ins[2] >= 0 else None
                st["s"], st["d"] = o.StrideH(), o.DilationHFactor()
                st["k"] = (int(st["w"].shape[2]), int(st["w"].shape[3]))
                st["same"] = o.Padding() == tflite.Padding.SAME
                st["groups"] = 1 if n == "CONV_2D" else shape(ins[0])[3]
            elif n == "PRELU":
                st["alpha"] = tensor(ins[1]).reshape(1, -1, 1, 1)
            elif n == "Convolution2DTransposeBias":
                st["w"] = tensor(ins[1]).permute(3, 0, 1, 2); st["b"] = tensor(ins[2])
                st["k"] = (int(st["w"].shape[2]), int(st["w"].shape[3]))
            s.steps.append(st)
        s.input = G.Inputs(0); s.output = G.Outputs(0)

    def forward(s, x):
        env = {s.input: x}
        for st in s.steps:
            n, ins, outs = st["name"], st["ins"], st["outs"]; a = env.get(ins[0])
            if n in ("CONV_2D", "DEPTHWISE_CONV_2D"):
                kh, kw = st["k"]
                if st["same"]:
                    hi, wi = shape(ins[0])[1:3]; ho, wo = shape(outs[0])[1:3]
                    ph, pw = same_pad(hi, ho, kh, st["s"], st["d"]), same_pad(wi, wo, kw, st["s"], st["d"])
                    a = F.pad(a, (pw[0], pw[1], ph[0], ph[1]))
                y = F.conv2d(a, st["w"], st["b"], stride=st["s"], dilation=st["d"], groups=st["groups"])
            elif n == "PRELU":
                y = torch.where(a >= 0, a, a * st["alpha"])
            elif n == "ADD":
                y = a + env[ins[1]]
            elif n == "CONCATENATION":
                y = torch.cat([env[i] for i in ins], 1)
            elif n == "MaxPoolingWithArgmax2D":
                y = F.max_pool2d(a, 2, 2); env[outs[1]] = a
            elif n == "MaxUnpooling2D":
                pre = env[ins[1]]
                size = tuple(int(v) for v in shape(outs[0])[1:3])
                up = lambda t: F.interpolate(t, size=size, mode="nearest")
                y = up(a) * (pre == up(F.max_pool2d(pre, 2, 2))).to(a.dtype)
            elif n == "Convolution2DTransposeBias":
                hi, ho = shape(ins[0])[1], shape(outs[0])[1]; s_ = ho // hi; k = st["k"][0]
                y = F.conv_transpose2d(a, st["w"], st["b"], stride=s_)
                p = max((hi - 1) * s_ + k - ho, 0)
                wo = shape(outs[0])[2]
                if p: y = y[:, :, p // 2: p // 2 + ho, p // 2: p // 2 + wo]
            else:
                raise ValueError(n)
            env[outs[0]] = y
        return env[s.output]
