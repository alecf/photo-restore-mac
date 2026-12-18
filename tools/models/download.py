#!/usr/bin/env python3
"""Download the model build inputs listed in manifest.json: pre-converted Core ML files from
Google Drive (`drive_id`, via gdown, which handles the large-file confirmation interstitial) and
files at a plain `url`. Verify their size, and record SHA-256 back into the manifest.

Run with uv:  uv run --python 3.12 --with-requirements tools/models/requirements.txt python tools/models/download.py
With --strict (CI), a SHA-256 that differs from the manifest is an error instead of an update.
"""
from __future__ import annotations

import hashlib
import json
import sys
import urllib.request
from pathlib import Path

import gdown

HERE = Path(__file__).resolve().parent
MANIFEST = HERE / "manifest.json"
CACHE = HERE / "cache"


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def main() -> int:
    strict = "--strict" in sys.argv[1:]
    CACHE.mkdir(parents=True, exist_ok=True)
    manifest = json.loads(MANIFEST.read_text())
    changed = False

    for model in manifest["models"]:
        dest = CACHE / model["filename"]
        expected = model.get("expected_mb", 0) * 1_000_000 * 0.7  # generous floor
        if dest.exists() and dest.stat().st_size >= expected:
            print(f"[cached] {model['name']} -> {dest} ({dest.stat().st_size/1e6:.1f} MB)")
        else:
            if "drive_id" in model:
                url = f"https://drive.google.com/uc?id={model['drive_id']}"
                print(f"[download] {model['name']} <- {url}")
                gdown.download(url, str(dest), quiet=False)
            else:
                url = model["url"]
                print(f"[download] {model['name']} <- {url}")
                # Via a .part file, so an interrupted download never looks cached.
                part = dest.with_name(dest.name + ".part")
                urllib.request.urlretrieve(url, part)
                part.replace(dest)
            if not dest.exists() or dest.stat().st_size < expected:
                size = dest.stat().st_size if dest.exists() else 0
                hint = " — Drive interstitial?" if "drive_id" in model else ""
                print(f"  ERROR: {model['name']} too small ({size} bytes){hint}")
                return 1

        digest = sha256(dest)
        if strict and model.get("sha256") != digest:
            print(f"  ERROR: {model['name']} sha256 {digest} != manifest {model.get('sha256')}")
            return 1
        if model.get("sha256") != digest:
            model["sha256"] = digest
            changed = True
        print(f"  size={dest.stat().st_size/1e6:.1f}MB sha256={digest[:16]}…")

    if changed:
        MANIFEST.write_text(json.dumps(manifest, indent=2) + "\n")
        print("manifest.json updated with SHA-256s")
    return 0


if __name__ == "__main__":
    sys.exit(main())
