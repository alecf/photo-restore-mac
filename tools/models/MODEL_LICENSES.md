# Photo Restore model files: sources and licenses

These Core ML files are redistributed under their upstream licenses. `RealESRGAN4x.mlmodel` and
the file `GFPGAN-ANE.mlmodel` is built from are john-rocky's conversions to Core ML
(https://github.com/john-rocky/CoreML-Models), which follow the licenses of the original
projects. `FaceParsing.mlpkgz` is converted from the upstream PyTorch weights by
`tools/models/convert_face_parsing.py` in https://github.com/alecf/photo-restore-mac.

| File | Model | Upstream | License |
|---|---|---|---|
| `RealESRGAN4x.mlmodel` | Real-ESRGAN x4plus | https://github.com/xinntao/Real-ESRGAN | BSD-3-Clause |
| `GFPGAN-ANE.mlmodel` | GFPGAN v1.4 | https://github.com/TencentARC/GFPGAN | Apache-2.0 (see its LICENSE for third-party components) |
| `FaceParsing.mlpkgz` | SegFormer-B2 face parsing | https://github.com/yakhyo/face-parsing | Code MIT; weights research or evaluation only (below) |

**Face-parsing weights are for research or evaluation use only.** yakhyo/face-parsing's code is
MIT, but its SegFormer-B2 weights were trained on CelebAMask-HQ
(https://github.com/switchablenorms/CelebAMask-HQ), which is restricted to non-commercial research
and educational use, starting from NVIDIA's ImageNet-pretrained MiT encoder, which is under the
NVIDIA Source Code License for SegFormer. Its §3.3 allows use only "non-commercially", defined as
"for research or evaluation purposes only", and a copy of the license must accompany any
redistribution (attached to the models release as `SegFormer-NVIDIA-LICENSE.txt`). Photo Restore
is a free, open-source project, but being free doesn't widen those terms: check them before using
these weights, and don't use them commercially.

**Modification notice (Apache-2.0 §4b):** `GFPGAN-ANE.mlmodel` is modified from john-rocky's
`GFPGAN.mlmodel`. Its modulated convolutions are rewritten into an equivalent form that runs on the
Apple Neural Engine, and its weights are stored as 16-bit floats. The script that does this is
`tools/models/rewrite_gfpgan_ane.py` in https://github.com/alecf/photo-restore-mac.

Full license texts (GFPGAN's, face-parsing's and NVIDIA's SegFormer license are also attached to
this release as `GFPGAN-LICENSE.txt`, `face-parsing-LICENSE.txt` and
`SegFormer-NVIDIA-LICENSE.txt`):
- Real-ESRGAN: https://github.com/xinntao/Real-ESRGAN/blob/master/LICENSE
- GFPGAN: https://github.com/TencentARC/GFPGAN/blob/master/LICENSE
- face-parsing (code): https://github.com/yakhyo/face-parsing/blob/1d65ad3ed5df47e2b5ae1b5cc2ffe9cabe6a4855/LICENSE
- SegFormer MiT encoder weights: https://github.com/NVlabs/SegFormer/blob/65fa8cfa9b52b6ee7e8897a98705abf8570f9e32/LICENSE
