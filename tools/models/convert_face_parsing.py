#!/usr/bin/env python3
"""Convert yakhyo/face-parsing's SegFormer-B2 face parser to FaceParsing.mlpkgz.

The model takes a 512×512 RGB face crop and returns a 512×512 map of CelebAMask-HQ class ids
(0 background, 1 skin, 2–13 brows, eyes, eyeglasses, ears, earrings, nose, mouth and lips, 14+
neck, necklace, clothing, hair and hat), the same contract as the zllrunning BiSeNet it replaces.
The app's face mask keeps FACE_CLASSES (below; earrings excluded). SegFormer-B2 is the variant
that still finds the face in blurry, low-contrast scans, where both BiSeNets return nothing
(see VALIDATION.md). ImageNet normalization and the argmax over the 19 class scores are inside
the model, so the app passes raw pixels and reads ids.

Upstream: https://github.com/yakhyo/face-parsing. Its code is MIT; its weights are for research
or evaluation use only (trained on CelebAMask-HQ, non-commercial research and educational use
only, from NVIDIA's MiT encoder weights under the NVIDIA Source Code License for SegFormer
§3.3). The model code is fetched at a pinned commit and the weights (segformer_b2.pt, from
download.py) are SHA-256-pinned in manifest.json.

Run (needs segformer_b2.pt in tools/models/cache, from download.py):
    uv run --python 3.12 --with-requirements tools/models/requirements.txt \
        python tools/models/convert_face_parsing.py

Writes tools/models/cache/FaceParsing.mlpkgz: an ML Program (fp16) zipped, because an
.mlpackage is a directory and the app downloads single files. It's a zip, named so that Safari
doesn't unzip it on download (ModelStore.packageArchiveExtension); the app unzips it before
compiling. As a neural-network .mlmodel the model runs about 5× slower.

Then it runs the model on the calibration faces (tools/models/calibration/) and checks its class
map against the PyTorch model's. Verifying runs the model with Core ML, so it needs macOS;
`--no-verify` also builds on x86_64 Linux (the torch wheels in requirements.txt are for x86_64
Linux and Apple Silicon only). The output is deterministic: the same inputs give
the same bytes on any platform.
"""
from __future__ import annotations

import argparse
import glob
import hashlib
import io
import json
import sys
import tempfile
import urllib.request
import uuid
import zipfile
from pathlib import Path

import coremltools as ct
import numpy as np
import torch
from PIL import Image

HERE = Path(__file__).resolve().parent
CACHE = HERE / "cache"
WEIGHTS = CACHE / "segformer_b2.pt"
PACKAGE = "FaceParsing.mlpackage"
CALIBRATION = sorted(glob.glob(str(HERE / "calibration" / "*.jpg")))

UPSTREAM = "https://github.com/yakhyo/face-parsing"
COMMIT = "1d65ad3ed5df47e2b5ae1b5cc2ffe9cabe6a4855"
SOURCES = {
    "models/segformer.py": "e4c1f94cfbb63ae0995e01db9c4485314173fccb43583ad548eb1d3b292a886c",
}
NUM_CLASSES = 19
SIZE = 512
MEAN = (0.485, 0.456, 0.406)
STD = (0.229, 0.224, 0.225)
# Classes FaceMask.swift pastes back (skin and features). The verify gate is on this mask, the
# part the app uses; the full class map is reported too.
FACE_CLASSES = (1, 2, 3, 4, 5, 6, 7, 8, 10, 11, 12, 13)
MIN_FACE_IOU = 0.99


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def fetch_sources() -> Path:
    """Fetch the upstream model code at COMMIT into the cache and return its root."""
    root = CACHE / f"face-parsing-{COMMIT[:12]}"
    for rel, digest in SOURCES.items():
        path = root / rel
        if not path.exists():
            url = f"https://raw.githubusercontent.com/yakhyo/face-parsing/{COMMIT}/{rel}"
            with urllib.request.urlopen(url) as resp:
                data = resp.read()
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        got = sha256(path.read_bytes())
        if got != digest:
            path.unlink()  # so the next run fetches it again
            sys.exit(f"{rel}: sha256 {got} != pinned {digest}")
    # Upstream's models/__init__.py also imports BiSeNet; an empty one keeps the import to SegFormer.
    (root / "models" / "__init__.py").write_text("")
    return root


class FaceParser(torch.nn.Module):
    """Raw 0–255 RGB in, class ids out: ImageNet normalization, SegFormer, argmax."""

    def __init__(self, net: torch.nn.Module):
        super().__init__()
        self.net = net
        self.register_buffer("mean", torch.tensor(MEAN).view(1, 3, 1, 1) * 255)
        self.register_buffer("inv_std", 1 / (torch.tensor(STD).view(1, 3, 1, 1) * 255))

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        scores = self.net((x - self.mean) * self.inv_std)
        return torch.argmax(scores, dim=1)


def attention_forward(self, x: torch.Tensor, h: int, w: int) -> torch.Tensor:
    """Upstream's EfficientSelfAttention.forward, except that head_dim comes from the layer width
    (c is always q.in_features). Traced, upstream's `c // num_heads` on the input shape becomes
    tensor arithmetic that coremltools can't convert to the reshapes it feeds."""
    b, n, c = x.shape
    head_dim = self.q.in_features // self.num_heads

    q = self.q(x).reshape(b, n, self.num_heads, head_dim).transpose(1, 2)

    if self.sr_ratio > 1:
        x = x.transpose(1, 2).reshape(b, c, h, w)
        x = self.sr(x).flatten(2).transpose(1, 2)
        x = self.norm(x)

    k = self.k(x).reshape(b, -1, self.num_heads, head_dim).transpose(1, 2)
    v = self.v(x).reshape(b, -1, self.num_heads, head_dim).transpose(1, 2)

    x = torch.nn.functional.scaled_dot_product_attention(q, k, v)
    x = x.transpose(1, 2).reshape(b, n, c)
    return self.proj(x)


def load_torch_model() -> FaceParser:
    sys.path.insert(0, str(fetch_sources()))
    from models import segformer

    segformer.EfficientSelfAttention.forward = attention_forward
    net = segformer.SegFormer(NUM_CLASSES, variant="segformer_b2")
    net.load_state_dict(torch.load(WEIGHTS, map_location="cpu", weights_only=True))
    return FaceParser(net).eval()


def convert(model: FaceParser) -> bytes:
    """Convert to an ML Program and return FaceParsing.mlpackage, zipped."""
    example = torch.zeros(1, 3, SIZE, SIZE)
    with torch.no_grad():
        traced = torch.jit.trace(model, example)
    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",  # fp16 compute and weights by default
        # macOS26 builds, but Core ML on macOS 27 can't load the result (error -14).
        minimum_deployment_target=ct.target.macOS15,
        inputs=[ct.ImageType(name="input", shape=example.shape, color_layout=ct.colorlayout.RGB)],
        outputs=[ct.TensorType(name="argmax_out")],
        skip_model_load=True,
    )
    spec = mlmodel.get_spec()

    meta = spec.description.metadata
    meta.shortDescription = (
        "SegFormer-B2 face parsing: a 512x512 RGB face crop to a 512x512 map of "
        "CelebAMask-HQ class ids. Converted by tools/models/convert_face_parsing.py in "
        "https://github.com/alecf/photo-restore-mac."
    )
    meta.author = f"Yakhyokhuja Valikhujaev, {UPSTREAM} @ {COMMIT[:12]}"
    meta.license = (
        "Code: MIT. Weights: research or evaluation use only. Trained on CelebAMask-HQ "
        "(non-commercial research and educational use only) from NVIDIA's MiT encoder weights "
        "(NVIDIA Source Code License for SegFormer, section 3.3, https://github.com/NVlabs/"
        "SegFormer/blob/65fa8cfa9b52b6ee7e8897a98705abf8570f9e32/LICENSE)."
    )
    # coremltools records the torch build, which carries a "+cpu" suffix on Linux. Record the
    # version alone so the bytes match on every platform.
    torch_version = torch.__version__.split("+")[0]
    meta.userDefined["com.github.apple.coremltools.source"] = f"torch=={torch_version}"
    for entry in spec.mlProgram.attributes["buildInfo"].immediateValue.dictionary.values:
        if entry.key.immediateValue.tensor.strings.values[0] == "coremltools-component-torch":
            entry.value.immediateValue.tensor.strings.values[0] = torch_version
    # The conversion date would change the bytes every day.
    del meta.userDefined["com.github.apple.coremltools.conversion_date"]

    # mlmodel.save() would write the package, but not reproducibly: its Manifest.json gets random
    # item ids, and the spec's protobuf map order (the metadata) varies between runs. So write
    # the same three files here, with fixed ids and deterministic serialization.
    ids = {n: str(uuid.uuid5(uuid.NAMESPACE_URL, f"{UPSTREAM}#{n}")).upper() for n in ("model", "weights")}
    manifest = {
        "fileFormatVersion": "1.0.0",
        "itemInfoEntries": {
            ids["model"]: {"author": "com.apple.CoreML", "description": "CoreML Model Specification",
                           "name": "model.mlmodel", "path": "com.apple.CoreML/model.mlmodel"},
            ids["weights"]: {"author": "com.apple.CoreML", "description": "CoreML Model Weights",
                             "name": "weights", "path": "com.apple.CoreML/weights"},
        },
        "rootModelIdentifier": ids["model"],
    }
    files = {
        "Manifest.json": json.dumps(manifest, indent=4, sort_keys=True).encode(),
        "Data/com.apple.CoreML/model.mlmodel": spec.SerializeToString(deterministic=True),
        "Data/com.apple.CoreML/weights/weight.bin": (Path(mlmodel.weights_dir) / "weight.bin").read_bytes(),
    }
    # Stored, not deflated: fp16 weights shrink only ~8%, and zlib builds differ between platforms.
    # Fixed timestamps and permissions, so the archive bytes depend only on the files.
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_STORED) as archive:
        for name, data in files.items():
            info = zipfile.ZipInfo(f"{PACKAGE}/{name}", date_time=(1980, 1, 1, 0, 0, 0))
            info.create_system = 3  # Unix
            info.external_attr = 0o644 << 16
            archive.writestr(info, data)
    return buf.getvalue()


def verify(model: FaceParser, archive: Path) -> bool:
    """Compare the Core ML class map with PyTorch's (fp32, CPU) on the calibration faces."""
    with tempfile.TemporaryDirectory() as tmp:
        with zipfile.ZipFile(archive) as z:
            z.extractall(tmp)
        return verify_package(model, Path(tmp) / PACKAGE)


def verify_package(model: FaceParser, package: Path) -> bool:
    ok = True
    face = np.array(FACE_CLASSES)
    # CPU_AND_GPU is what the app uses (CoreMLFaceParser).
    for compute_units in (ct.ComputeUnit.CPU_ONLY, ct.ComputeUnit.CPU_AND_GPU):
        mlmodel = ct.models.MLModel(str(package), compute_units=compute_units)
        worst_iou, worst_agree = 1.0, 1.0
        for name in CALIBRATION:
            image = Image.open(name).convert("RGB").resize((SIZE, SIZE), Image.BILINEAR)
            x = torch.from_numpy(np.asarray(image, dtype=np.float32)).permute(2, 0, 1)[None]
            with torch.no_grad():
                ref = model(x)[0].numpy()
            got = np.asarray(mlmodel.predict({"input": image})["argmax_out"]).reshape(SIZE, SIZE)
            agree = float((got == ref).mean())
            ref_face, got_face = np.isin(ref, face), np.isin(got, face)
            union = (ref_face | got_face).sum()
            iou = float((ref_face & got_face).sum() / union) if union else 1.0
            worst_iou, worst_agree = min(worst_iou, iou), min(worst_agree, agree)
            print(f"  {compute_units.name:11s} {Path(name).stem:18s} classes agree {agree:.2%}  "
                  f"face mask IoU {iou:.4f}  face {ref_face.mean():.0%} of crop")
        print(f"  {compute_units.name}: worst face mask IoU {worst_iou:.4f} (gate {MIN_FACE_IOU}), "
              f"worst class agreement {worst_agree:.2%}")
        ok &= worst_iou >= MIN_FACE_IOU
    return ok


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--out", default=str(CACHE / "FaceParsing.mlpkgz"))
    ap.add_argument("--no-verify", action="store_true")
    args = ap.parse_args()
    if sys.platform != "darwin" and not args.no_verify:
        print("verifying runs the model, which needs macOS: use --no-verify to only build", file=sys.stderr)
        return 1
    if not args.no_verify and not CALIBRATION:
        print("no calibration images in tools/models/calibration/", file=sys.stderr)
        return 1

    if not WEIGHTS.exists():
        sys.exit(f"missing {WEIGHTS}: run tools/models/download.py first")
    model = load_torch_model()
    data = convert(model)
    out = Path(args.out)
    out.write_bytes(data)
    print(f"saved {out}  size={len(data)}  sha256={sha256(data)}")

    if args.no_verify:
        return 0
    if not verify(model, out):
        print("FAIL: Core ML face mask differs from PyTorch's")
        return 1
    print("PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
