"""Rebuild the bundled English embedding table using Python's standard library."""
import array
import base64
import json
import struct
import sys
import urllib.request
from pathlib import Path

RELEASE = "389b9f64be5aa4ae7a6bc6fe95ef20ce485ae5da"
BASE = f"https://huggingface.co/minishlab/potion-base-2M/resolve/{RELEASE}/"


def read(name):
    if len(sys.argv) > 1:
        return (Path(sys.argv[1]) / name).read_bytes()
    with urllib.request.urlopen(BASE + name) as response:
        return response.read()


raw = read("model.safetensors")
size = struct.unpack_from("<Q", raw)[0]
tensor = json.loads(raw[8:8+size])["embeddings"]
vocab = json.loads(read("tokenizer.json"))["model"]["vocab"]
count, width = tensor["shape"]
assert tensor["dtype"] == "F32" and width == 64 and count == len(vocab)
lo, hi = tensor["data_offsets"]
values = array.array("f", raw[8+size+lo:8+size+hi])
if sys.byteorder != "little":
    values.byteswap()
weights = bytearray()
scales = bytearray()
for start in range(0, len(values), width):
    row = values[start:start+width]
    scale = max(map(abs, row)) / 127 or 1.0
    scales.extend(struct.pack("<f", scale))
    weights.extend(round(x / scale) & 255 for x in row)
data = {"vocab": sorted(vocab, key=vocab.get), "scales": base64.b64encode(scales).decode(),
        "weights": base64.b64encode(weights).decode()}
(Path(__file__).resolve().parents[1] / "recall/potion.json").write_text(json.dumps(data, separators=(",", ":")) + "\n")
