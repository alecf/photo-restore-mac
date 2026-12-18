# U2 — Core ML model validation results

Date: 2026-05-29 · Apple Silicon, Core ML runtime via coremltools.

Adopted the pre-converted Core ML artifacts from `john-rocky/CoreML-Models` (see `manifest.json`
for Drive ids, sizes, licenses, and pinned SHA-256s) rather than converting from scratch.
Validated each against a PyTorch reference produced by the existing `photo-restore` pipeline
(`gen_reference.py`, run in that project's venv) on a **facexlib-aligned 512×512 face crop** taken
from `inputs/77ishIMG_1210.jpeg`.

| Model | Input → Output | SSIM vs PyTorch | PSNR | Gate | Verdict |
|---|---|---|---|---|---|
| Real-ESRGAN x4plus | Image 512 → 2048 | **0.9978** | 56.0 dB | ≥0.98 (deterministic) | ✅ PASS |
| GFPGAN v1.4 | Image 512 → 512 | 0.8336 | 26.6 dB | ≥0.80 (generative) | ✅ PASS (visually confirmed) |
| Face-parsing (BiSeNet, replaced in `models-v3`) | Image 512 → class map | n/a (sanity) | — | shape + ≥3 classes | ✅ PASS |

## Why GFPGAN uses a looser gate
GFPGAN is **generative** — a StyleGAN decoder regenerates the face from a learned prior, so two
valid builds produce visibly-similar but pixel-different restorations. A side-by-side of input vs
Core ML vs PyTorch (`/tmp/pr-ref/gfpgan_compare.png` when regenerated) shows both outputs are
sharp, faithful restorations; the 0.83 SSIM is texture/tone micro-variation, **not** a conversion
defect. (A defect looks like garbage — Real-ESRGAN's 0.998 confirms the image-in/image-out
conversion path itself is sound.) Deterministic models keep the strict ≥0.98 gate; generative
models get a structural-sanity gate + visual confirmation.

## Implication for U6 (flag)
The adopted GFPGAN is **not** the same checkpoint/build as `photo-restore`'s spandrel GFPGAN v1.4,
so the final Swift face region will differ from `../photo-restore/outputs/` at ~0.83-SSIM level.
**U6's face gate should therefore validate restoration quality (visual + structural similarity),
not strict pixel parity against the old CLI outputs.** This matches the project's north star (a
great restoration app, not a bit-for-bit CLI clone). If exact CLI parity is ever required, the
fallback is converting the *same* `GFPGANv1.4.pth` via the clean arch (`tools/convert/`, deferred).

## Face-parsing note
The adopted face-parsing model is BiSeNet (`zllrunning/face-parsing.PyTorch`), a *different* model
from facexlib's internal parsenet. It yields a 19-class face mask suitable for feathered paste-back
(U6); it won't reproduce facexlib's exact mask, which is fine for the paste-back's purpose.
(Replaced by SegFormer-B2 in `models-v3`; see "Face parsing: SegFormer-B2" below.)

## Reproduce
```
uv run --with gdown python tools/models/download.py
../photo-restore/.venv/bin/python tools/models/gen_reference.py \
    ../photo-restore/inputs/77ishIMG_1210.jpeg /tmp/pr-ref
uv run --with coremltools,pillow,numpy,scikit-image python tools/models/validate.py
```
Models live (gitignored) in `tools/models/cache/`; they're re-hosted with pinned SHA-256s on the
GitHub release `ModelRegistry.baseURL` names (see `HOSTING.md`).

## GFPGAN on the Neural Engine (2026-11-04)

The adopted `GFPGAN.mlmodel` returns a flat brown square on the Neural Engine (macOS 27). Its
StyleGAN2 weight-demodulation sums reach ~2.6e6, past the fp16 maximum of 65504, so they become
inf and the decoder's activations collapse to 0. Its 23 modulated/to-RGB convs also build their
weights at runtime, which the Neural Engine can't run, so they fell back to the CPU.

`rewrite_gfpgan_ane.py` rewrites those convs into the equivalent non-fused form with constant
weights and power-of-two scale factors that cancel exactly, then stores the weights as fp16. The
result, `GFPGAN-ANE.mlmodel` (174 MB, deterministic SHA-256), has every layer placed on the
Neural Engine and runs at ~45 ms per face (vs ~1 s on the GPU for the original).

| Rewritten model, vs original on CPU | Worst PSNR (26 held-out inputs) |
|---|---|
| Neural Engine (`.all`) | 55.5 dB |
| GPU (`.cpuAndGPU`) | 54.8 dB |
| CPU | 58.8 dB |

Held-out inputs: whole photos and crops from five public-domain portraits, the test fixture, and
synthetic black/white/gray/red/noise images. The largest intermediate value (out of 506 checked) is
~2.1e3, 31× below the fp16 maximum; the pure red image produces it, not a real face. The script
re-runs a shorter version of this check every time it builds, with gates of 50 dB and 8× headroom.

GitHub's macOS runners have no Neural Engine, so in CI the PSNR check runs on CPU/GPU and the fp16
headroom check is the overflow guard. `FaceRestorerIntegrationTests` checks real Neural Engine output
and needs the model files, so it runs locally, not in CI. Run it after any change to the rewrite.

```
uv run --python 3.12 --with-requirements tools/models/requirements.txt \
    python tools/models/rewrite_gfpgan_ane.py
```

## Face parsing: SegFormer-B2 (2026-12-16)

The pipeline parses the original, still-degraded face crop, so the parser has to find faces in
blurry, low-contrast scans. If it returns an empty mask, the restored face is never pasted back.

Every candidate ran on 31 facexlib-aligned faces from 11 old photos (public-domain portraits, a
1920s family group, a 1930s group with small, soft faces, and the test fixtures):

| Model | Result |
|---|---|
| BiSeNet (zllrunning, `models-v2`) | Empty mask on 4 blurry, low-contrast faces |
| yakhyo ResNet18 v2 / ResNet34 v2 | Empty masks on the same 4; ResNet18 also loses large parts of the face on 3 faces the old model handles |
| yakhyo SegFormer-B0 / B1 | Blotchy masks that spill onto hair and clothing |
| yakhyo SegFormer-B2 | A usable mask on 3 of those 4 faces and a partial one on the fourth; as good as the others on clean faces |

`convert_face_parsing.py` converts SegFormer-B2 to an ML Program with fp16 weights and compute.
Its class map matches PyTorch's (fp32): worst face-mask IoU 0.996 over the 31 faces on the
GPU. Median time per face on an M-series Mac:

| Build | Time per face |
|---|---|
| BiSeNet `.mlmodel` (`.all`) | 21 ms |
| SegFormer-B2 neural-network `.mlmodel` | 236 ms |
| SegFormer-B2 ML Program, `.cpuAndGPU` (shipped) | 44 ms |
| SegFormer-B2 ML Program, `.all` | 58 ms (p90 174 ms) |
| SegFormer-B2 ML Program, `.cpuAndNeuralEngine` | ~1.2 s |

So the app runs the parser on the CPU and GPU (`CoreMLFaceParser`). The ML Program is built for
the macOS 15 opset: coremltools 9.0's macOS 26 opset gives a model that Core ML on macOS 27 can't
load (error -14).

The script checks the face mask against PyTorch's on the calibration faces, on the CPU and the
GPU, with a 0.99 IoU gate, unless run with `--no-verify` (as the Linux build job does; the PR's
macOS `verify` job runs the check):

```
uv run --python 3.12 --with-requirements tools/models/requirements.txt \
    python tools/models/convert_face_parsing.py
```
