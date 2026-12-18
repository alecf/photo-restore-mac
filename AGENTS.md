# Agent Instructions

This file is the one home for agent rules. `CLAUDE.md` only imports it; put new rules here.

## Pull Requests

- PR titles MUST follow the [Conventional Commits](https://www.conventionalcommits.org/) spec:
  `<type>[optional scope]: <description>`
  - Common types: `feat`, `fix`, `docs`, `style`, `refactor`, `perf`, `test`, `build`, `ci`, `chore`.
  - Use the imperative mood and keep the description concise (e.g. `fix: clamp slider to photo bounds`).
  - Add a scope when it clarifies the area touched (e.g. `fix(slider): ...`).

## Code review

Every PR MUST get a code review before it is opened or marked ready for review:

- Run `/code-review` in a fresh subagent so it reviews the diff with a fresh context, not the one
  that wrote the change.
- Fix every issue it recommends, or say in the PR description why one doesn't apply.
- After fixing, run `/code-review` again in a new subagent, and repeat until it reports nothing
  left to fix.
- Do this again for any later commits pushed to the PR.
- Bot PRs (Dependabot) are opened without a review: run it before merging one instead. Changes the
  bump needs in order to work (a model rebuild, a pin fix, renamed action inputs) go on the bot's
  branch and get the full review loop above; other fixes go in a follow-up PR.

## Landing page (`site/index.html`)

The GitHub Pages site is published from `site/` by `.github/workflows/deploy-pages.yml`, on every
release and on any push to `site/**`.

- **Updates automatically:** the version number and the download link. The page reads both from
  the newest `<item>` in `site/appcast.xml`, which the Release workflow writes. Don't hardcode
  either one in the HTML.
- **Needs a manual edit:** everything else. In any PR that makes a user-visible change, check
  whether the page still describes the app correctly, and update `site/index.html` in the same PR
  if it doesn't. In particular:
  - *What it does* / *How it works*: new, removed or reordered pipeline steps, output sizes,
    settings, or batch behavior.
  - *Your photos stay on your Mac*: anything the app sends or fetches over the network, how outputs
    are written, and the models table (names, jobs, licenses, the ~296 MB total, which is `ModelRegistry.totalBytes`).
  - *Requirements* (hero line and FAQ): minimum macOS version (`project.yml` `deploymentTarget`),
    and supported architectures (the DMG is currently `arm64` only).
  - *FAQ*: signing and Gatekeeper steps (rewrite this entry if the app becomes Developer-ID signed
    and notarized), offline model install, and how updates are delivered.
- Keep the page plain static HTML with no build step. Preview it with
  `cd site && python3 -m http.server` (the version lookup doesn't work over `file://`).

## Models (`tools/models/`, `ModelRegistry.swift`)

The app downloads its Core ML models from a GitHub release (`ModelRegistry.baseURL`, currently
`models-v3`). `ModelRegistry.swift` is the source of truth: release tag, file names, sizes and
SHA-256s. The **Models** workflow (`.github/workflows/models.yml`) builds the files on a Linux
runner and publishes the release. Never build or upload model files from a local machine for a
release.

A published release is never modified. The workflow fails if a release's assets stop matching the
pins, and the app rejects any file whose SHA-256 doesn't match.

**Changes that need a model rebuild.** Anything that changes the bytes of a model file:
- `tools/models/rewrite_gfpgan_ane.py`, its pinned scale factors
  (`tools/models/gfpgan_ane_scales.json`, regenerated with `--calibrate`),
  `tools/models/convert_face_parsing.py` (including its pinned upstream `COMMIT`), or
  `tools/models/requirements.txt` when the built files stop matching the pins (see below).
- An upstream model in `tools/models/manifest.json`, or adding or removing a model.

For these, in the same PR:
1. Point `ModelRegistry.baseURL` at a new tag (`models-v3`, and so on).
2. Update the changed model's `sha256` and `sizeBytes`, and bump its `version`. The compiled
   cache is keyed by version, so existing installs fetch and compile the new file.
3. Get the new pins from the PR's Models run: it rebuilds and its "Check built files against pins"
   step prints each file's size and SHA-256. Locally, the commands in `tools/models/HOSTING.md`
   print the same values.
4. Update the docs that state model names or sizes: README, `tools/models/HOSTING.md`,
   `MODEL_LICENSES.md`, and the landing page (see above).

Wait for the PR's `verify` job before merging: it's the only CI check of the rewritten model's
quality, it isn't a required check, and publishing on `main` doesn't repeat it.

CI has no Neural Engine, so before merging a rewrite change, also run `swift test --filter
FaceRestorerIntegrationTests` in `RestoreEngine/` on Apple Silicon with the new model in
`tools/models/cache/`. For a face-parsing change, run `RestorePipelineIntegrationTests` too: it
pastes restored faces back through the parser's mask.

After merge, the Models run on `main` publishes the new release. Until it succeeds, new downloads
get a 404, so don't start an app release before then.

**Bumps to `tools/models/requirements.txt`** (usually from Dependabot) are a rebuild only if they
change the bytes. Read the PR's Models run:
- "Check built files against pins" fails: the bytes changed. Push the rebuild steps above onto the
  branch by hand, the Apple Silicon test run included, and retitle the PR `build(models): ...` so
  the changelog lists it (Dependabot stops rebasing a PR once someone else commits to it).
- It passes: no new tag is needed. Still wait for the `verify` job before merging (see above).
  For a `gdown` bump, check the "Download original models" log of the PR's first `verify` run:
  the Linux `build` job may hit the original-models cache and download nothing.
- "Download original models", "Build GFPGAN-ANE.mlmodel" or "Build FaceParsing.mlpackage.zip"
  fails: read its log. A dependency install error means the new version doesn't work with the
  other pins (close the PR, or fix the pins on its branch); a download error is a `gdown` or
  Google Drive problem, or for `segformer_b2.pt`, a GitHub one.
- `torch` and `torchvision` are pinned by wheel URL, which Dependabot doesn't update. Move them by
  hand when a `coremltools` bump raises the newest torch it supports (see `requirements.txt`).

**Changes that don't.** Swift-side changes to how the app uses a model, such as compute units,
pre- or post-processing, or which output it reads, leave the files alone. No new tag is needed.
- Moving a model to a different compute unit: compare its raw output across `MLComputeUnits`. The
  Neural Engine computes in fp16, and GFPGAN's original build failed only there.
  `FaceRestorerIntegrationTests` shows how to check raw output.
- Changing a model's inputs, outputs or architecture is a rebuild (see above).


## Agent skills (`skills-lock.json`)

Project skills (currently all of [jakubkrehel/skills](https://github.com/jakubkrehel/skills)) are
pinned in `skills-lock.json` and installed into `.agents/skills/`, with links in `.claude/skills/`.
Both directories are gitignored. A Claude Code `SessionStart` hook (`.claude/settings.json`) runs
`scripts/install-skills.sh`, which restores them whenever the lockfile changes. Other agents can run
the script by hand (it needs Node.js for `npx`).

To add or update skills, use the skills CLI and commit the updated `skills-lock.json`:
- `npx skills add <owner/repo> --skill <name> --agent claude-code -y`
- `npx skills update -p -y`
