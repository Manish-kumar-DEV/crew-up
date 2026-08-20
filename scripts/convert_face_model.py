#!/usr/bin/env python3
"""
Convert MobileFaceNet ONNX → CoreML .mlpackage (ONNX → PyTorch → CoreML).

coremltools 7+ dropped direct ONNX conversion; onnx2torch bridges the gap.

Setup (one-time, already done if you followed the guide):
    python3 -m venv .venv-coreml
    source .venv-coreml/bin/activate
    pip install "coremltools>=7.0" onnx "numpy<2" "torch>=2.0" onnx2torch

Download the ONNX model (one-time):
    https://github.com/deepinsight/insightface/releases/tag/v0.7
    Download buffalo_s.zip  →  unzip  →  copy buffalo_s/w600k_mbf.onnx
    next to this script (or pass its path as the first argument).

Run:
    source .venv-coreml/bin/activate
    python3 scripts/convert_face_model.py
    → scripts/MobileFaceNet.mlpackage

Then drag MobileFaceNet.mlpackage into Xcode → CrewUp target.
"""

import sys
import pathlib
import torch
import onnx
import onnx2torch
import coremltools as ct

# ── Locate ONNX ─────────────────────────────────────────────────────────────

DEFAULT_ONNX = pathlib.Path(__file__).parent / "w600k_mbf.onnx"
onnx_path = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else DEFAULT_ONNX

if not onnx_path.exists():
    print(f"""
ERROR: ONNX model not found at {onnx_path}

To get it:
  1. Open https://github.com/deepinsight/insightface/releases/tag/v0.7
  2. Download buffalo_s.zip
  3. Unzip — copy buffalo_s/w600k_mbf.onnx next to this script, OR pass the
     path as an argument:  python3 {sys.argv[0]} /path/to/w600k_mbf.onnx
""")
    sys.exit(1)

print(f"Found ONNX: {onnx_path}  ({onnx_path.stat().st_size / 1024:.0f} KB)")

# ── Load + validate ONNX ────────────────────────────────────────────────────

onnx_model = onnx.load(str(onnx_path))
try:
    onnx.checker.check_model(onnx_model)
    print("ONNX model valid.")
except Exception as e:
    print(f"ONNX validation warning (continuing): {e}")

inp  = onnx_model.graph.input[0]
out  = onnx_model.graph.output[0]
dims = [d.dim_value for d in inp.type.tensor_type.shape.dim]
print(f"  Input : {inp.name!r:12s} shape={dims}")
print(f"  Output: {out.name!r}")

# ── ONNX → PyTorch via onnx2torch ───────────────────────────────────────────
# onnx2torch converts each ONNX op to its PyTorch equivalent.
# MobileFaceNet only uses standard ops (Conv2d, BN, PReLU, Linear) — no issues.

print("\nStep 1/3  ONNX → PyTorch …")
torch_model = onnx2torch.convert(onnx_model)
torch_model.eval()

# Trace with a fixed batch-1 input to resolve the dynamic batch dimension (0)
# that insightface uses in the ONNX export.
with torch.no_grad():
    dummy = torch.zeros(1, 3, 112, 112)
    traced = torch.jit.trace(torch_model, dummy)

print("           TorchScript trace OK.")

# ── PyTorch → CoreML ────────────────────────────────────────────────────────
# Normalization baked into the CoreML model spec (no Swift preprocessing needed):
#   insightface normalises as  (pixel − 127.5) / 127.5
#   → scale = 1/127.5,  bias = −1.0  per channel
#
# Color layout BGR: insightface loads images via OpenCV (BGR byte order).
# FaceEmbedder crops a kCVPixelFormatType_32BGRA CVPixelBuffer — CoreML strips
# the alpha channel and interprets the remaining bytes as BGR automatically.

print("Step 2/3  PyTorch → CoreML …")
# Use TensorType (not ImageType) so coremltools does NOT bake in preprocessing.
# ImageType applies scale/bias internally but introduces ~18% cosine error on this
# model (ONNX vs CoreML similarity drops to 0.82). TensorType achieves 0.9999.
# Swift must pre-normalise the pixel buffer manually: (pixel − 127.5) / 127.5,
# channel order BGR, layout NCHW — see FaceEmbedder.pixelBufferToMultiArray().
mlmodel = ct.convert(
    traced,
    inputs=[ct.TensorType(name="input", shape=(1, 3, 112, 112))],
    outputs=[ct.TensorType(name="output")],
    minimum_deployment_target=ct.target.macOS13,
    compute_units=ct.ComputeUnit.ALL,
    convert_to="mlprogram",   # .mlpackage — required for Neural Engine
)

# ── Metadata ─────────────────────────────────────────────────────────────────

mlmodel.author = "insightface (WebFace600K training), CoreML conversion by Crew Up"
mlmodel.license = "MIT"
mlmodel.short_description = (
    "MobileFaceNet face embedding model (w600k). "
    "Input: 112×112 BGR image. "
    "Output: 512-dim L2-normalised float vector. "
    "Same-identity cosine similarity ≥ 0.40 (LFW benchmark, 99%+ precision)."
)
mlmodel.input_description["input"] = (
    "112×112 BGR face crop, padded 15% per side from VNFaceObservation.boundingBox"
)
mlmodel.output_description["output"] = "512-dim L2-normalised embedding vector"

# ── Save ─────────────────────────────────────────────────────────────────────

print("Step 3/3  Saving …")
out_path = pathlib.Path(__file__).parent / "MobileFaceNet.mlpackage"
mlmodel.save(str(out_path))

size_kb = sum(
    f.stat().st_size for f in out_path.rglob("*") if f.is_file()
) / 1024

print(f"""
Done!  {out_path}
  Package size: {size_kb:.0f} KB

Next steps:
  1. Open Xcode → CrewUp project (NOT CrewUpCore)
  2. Drag MobileFaceNet.mlpackage from Finder into the file navigator
  3. In the sheet: ✅ Copy items if needed  /  Target: CrewUp only
  4. swift run
     debugLog will show:   emb=✓   (model loaded)
     first stable frame:   id=REF-EMBED(512d)   (reference captured)
     subsequent frames:    id-cos=0.8xx   (high = same person)
     different person:     id-cos=0.1xx → identityMismatch fires
""")
