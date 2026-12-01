"""The app's stock file, `<id>.stock`.

    bytes 0…3   "STOK"
    bytes 4…7   header length in bytes, unsigned 32-bit little-endian
    header      UTF-8 JSON, padded with spaces to a multiple of 4 bytes
    table       size³ RGB colours as IEEE half floats, little-endian, red fastest then green
                then blue (the .cube and CIColorCube order): size³ · 3 · 2 bytes

The table maps log-encoded scene light (header `input`, see `logspace`) to display sRGB
(gamma-encoded, 0…1). Header fields: see the README. Readers ignore keys they don't know;
FORMAT goes up only when a field they read changes meaning.
"""
import itertools
import json
import struct

import numpy as np

MAGIC = b"STOK"
FORMAT = 1


def write(path, header, table):
    """`table`: (n, n, n, 3) indexed [b][g][r]."""
    n = table.shape[0]
    assert table.shape == (n, n, n, 3), table.shape
    header = {"format": FORMAT, **header, "size": n}
    text = json.dumps(header, indent=2, ensure_ascii=False).encode("utf-8")
    text += b" " * (-len(text) % 4)
    data = np.ascontiguousarray(table, dtype="<f2").tobytes()
    with open(path, "wb") as f:
        f.write(MAGIC + struct.pack("<I", len(text)) + text + data)


def read(path):
    """(header, table [b][g][r] as float64)."""
    with open(path, "rb") as f:
        blob = f.read()
    if blob[:4] != MAGIC:
        raise ValueError(f"{path}: not a stock file")
    (length,) = struct.unpack("<I", blob[4:8])
    header = json.loads(blob[8:8 + length])
    if not 1 <= header.get("format", 0) <= FORMAT:
        raise ValueError(f"{path}: stock format {header.get('format')}, this tool reads 1…{FORMAT}")
    n = header["size"]
    table = np.frombuffer(blob[8 + length:], dtype="<f2")
    if table.size != n ** 3 * 3:
        raise ValueError(f"{path}: table has {table.size} values, expected {n ** 3 * 3}")
    return header, table.astype(float).reshape(n, n, n, 3)


def apply(table, codes):
    """Trilinear lookup of log codes (…, 3) in a [b][g][r] table, as the GPU does."""
    n = table.shape[0]
    c = np.clip(np.asarray(codes, dtype=float), 0.0, 1.0) * (n - 1)
    i = np.minimum(np.floor(c).astype(int), n - 2)
    t = c - i
    out = 0.0
    for corner in itertools.product((0, 1), repeat=3):  # (r, g, b) offsets
        d = np.array(corner)
        w = np.prod(np.where(d == 1, t, 1 - t), axis=-1, keepdims=True)
        out = out + w * table[i[..., 2] + d[2], i[..., 1] + d[1], i[..., 0] + d[0]]
    return out
