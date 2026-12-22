# Model hosting

The app downloads its Core ML models on first launch, keeping them out of the signed app bundle.
They're hosted as assets on a GitHub release of this repo:

    https://github.com/alecf/photo-restore-mac/releases/tag/models-v3

`ModelRegistry.baseURL` points at that release's download path. Downloads from a public repo's
releases are free, have no bandwidth cap, and allow files up to 2 GB.

| File | Bytes | Source |
|---|---|---|
| `RealESRGAN4x.mlmodel` | 66,857,221 | `download.py`, unchanged |
| `GFPGAN-ANE.mlmodel` | 173,946,571 | `rewrite_gfpgan_ane.py` applied to `download.py`'s `GFPGAN.mlmodel` |
| `FaceParsing.mlpkgz` | 55,006,183 | `convert_face_parsing.py` applied to `download.py`'s `segformer_b2.pt` |

`FaceParsing.mlpkgz` is `FaceParsing.mlpackage`, an ML Program, which is a directory, zipped so it
downloads as one file. It isn't named `.zip` because Safari unzips those on download and deletes
the archive. The zip is stored (uncompressed) with fixed timestamps so its bytes are reproducible;
the app unpacks it before compiling.

SHA-256s are pinned in `RestoreEngine/Sources/RestoreEngine/Models/ModelRegistry.swift`.

## Publishing

The **Models** workflow (`.github/workflows/models.yml`) builds and publishes the release;
nothing is uploaded from a developer machine. It reads the tag, file names and SHA-256s from
`ModelRegistry.swift`. Its `build` job runs on Linux, because neither build step runs Core ML and
both give byte-identical output on any platform:

1. downloads the originals (`download.py --strict`, cached between runs),
2. builds `GFPGAN-ANE.mlmodel` (`rewrite_gfpgan_ane.py --no-verify`, Python packages pinned in
   `requirements.txt` so the bytes are reproducible),
3. builds `FaceParsing.mlpkgz` (`convert_face_parsing.py --no-verify`),
4. checks every file against the pins (`check_pins.py`),
5. on `main` only, creates the release (marked not-latest, so the app's own releases stay
   latest) with the models, `MODEL_LICENSES.md`, and the GFPGAN, face-parsing and NVIDIA
   SegFormer licenses, then checks the published assets' digests against the pins.

It only runs when model tooling, `ModelRegistry.swift` or the workflow changes. On pull requests
`build` always runs steps 1–4, so tooling changes are proven to reproduce the pinned bytes. On
`main`, if the release already exists, it only checks the release's asset digests (no rebuild, no
download). Published releases are never modified: see AGENTS.md for how to ship a changed model.

On pull requests a `verify` job also runs on macOS, because GFPGAN's PSNR and fp16 headroom checks
and the face parser's comparison with PyTorch run the models with Core ML. `main` doesn't repeat
it: bytes that match the pins are the bytes verified on the PR. It isn't a required check, so wait
for it before merging a model change.

To reproduce the build locally (on Apple Silicon, or `--no-verify` on x86_64 Linux: the pinned
torch wheels cover only those two):

```
uv run --python 3.12 --with-requirements tools/models/requirements.txt python tools/models/download.py
uv run --python 3.12 --with-requirements tools/models/requirements.txt python tools/models/rewrite_gfpgan_ane.py
uv run --python 3.12 --with-requirements tools/models/requirements.txt python tools/models/convert_face_parsing.py
python3 tools/models/check_pins.py
```

## Changing a model

Point `baseURL` at a new release tag (`models-v4`), update the changed model's pins, and bump its
`version` in `ModelRegistry`. Merging that to `main` makes the workflow publish the new release. The compiled cache is keyed by version, so existing installs fetch
and compile the new file. Old releases can stay up for older app versions.

## Checking the URLs

```
curl -fsIL "https://github.com/alecf/photo-restore-mac/releases/download/models-v3/GFPGAN-ANE.mlmodel" | grep -iE "^HTTP|content-length"
```
