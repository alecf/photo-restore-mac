# Photo Restore model files: sources and licenses

These Core ML files are redistributed under their upstream licenses. `RealESRGAN4x.mlmodel` and
the file `GFPGAN-ANE.mlmodel` is built from are john-rocky's conversions to Core ML
(https://github.com/john-rocky/CoreML-Models), which follow the licenses of the original
projects. `FaceParsing.mlpackage.zip` is converted from the upstream PyTorch weights by
`tools/models/convert_face_parsing.py` in https://github.com/alecf/photo-restore-mac.

| File | Model | Upstream | License |
|---|---|---|---|
| `RealESRGAN4x.mlmodel` | Real-ESRGAN x4plus | https://github.com/xinntao/Real-ESRGAN | BSD-3-Clause |
| `GFPGAN-ANE.mlmodel` | GFPGAN v1.4 | https://github.com/TencentARC/GFPGAN | Apache-2.0 (see its LICENSE for third-party components) |
| `FaceParsing.mlpackage.zip` | SegFormer-B2 face parsing | https://github.com/yakhyo/face-parsing | MIT |

**Modification notice (Apache-2.0 §4b):** `GFPGAN-ANE.mlmodel` is modified from john-rocky's
`GFPGAN.mlmodel`. Its modulated convolutions are rewritten into an equivalent form that runs on the
Apple Neural Engine, and its weights are stored as 16-bit floats. The script that does this is
`tools/models/rewrite_gfpgan_ane.py` in https://github.com/alecf/photo-restore-mac.

Full license texts (GFPGAN's and face-parsing's are also attached to this release as
`GFPGAN-LICENSE.txt` and `face-parsing-LICENSE.txt`):
- Real-ESRGAN: https://github.com/xinntao/Real-ESRGAN/blob/master/LICENSE
- GFPGAN: https://github.com/TencentARC/GFPGAN/blob/master/LICENSE
- face-parsing: https://github.com/yakhyo/face-parsing/blob/main/LICENSE
