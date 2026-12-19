# Contributing

## Setup (Apple Silicon Mac)

Set `WORKBENCH_CLONE_URL` to the HTTPS clone URL shown by the Workbench repository in Forgejo. Workbench pins the MLX Agent revision in the `vendor/mlx-agent` submodule.

```bash
git clone --no-recurse-submodules "${WORKBENCH_CLONE_URL:?Set the Workbench clone URL}" mlx-workbench
cd mlx-workbench
git config --local submodule.vendor/mlx-agent.url "${WORKBENCH_CLONE_URL%/*}/mlx-agent.git"
git submodule update --init -- vendor/mlx-agent
make install   # .venv + ML packages
make test
make start
```

## Sync the engine checkout

On eligible pushes to MLX Agent `main`, the `pin-consumers` job starts
Workbench's `pin-engine` workflow. Maintainers can also run it on demand.
The workflow fetches MLX Agent `main` and commits a changed submodule
revision directly to Workbench `main`. Its `CONSUMER_DISPATCH_TOKEN` needs
read access to engine contents and write access to Workbench contents.

After pulling Workbench changes, update the local submodule and compare
the pinned revision with the checked-out revision. The two hashes should match.

```bash
git submodule update --init -- vendor/mlx-agent
git rev-parse HEAD:vendor/mlx-agent
git -C vendor/mlx-agent rev-parse HEAD
```

## Layout

- `mlx_workbench/` — configuration, subprocess bridge, compatibility utilities
- `vendor/mlx-agent/` — git submodule (CLI source of truth)
- `.venv/` — local Python 3.12 + convert/serve packages (gitignored)
- `mlx-mac/` — native SwiftUI app; `mlx-mac/assets/app-icon.svg` is the icon
  master (regenerate the PNGs with `python3 scripts/export_app_icon.py`)
- `tests/` — unittest, fake subprocess runner (no live Hub)
- `Makefile` — `install` / `start` / `test` / `dmg` / …

## App icon and DMG

The app icon lives in `mlx-mac/assets/app-icon.svg` (1024×1024 squircle) and
is compiled into the app from `AppIcon.appiconset` at build time. After
changing the SVG's embedded artwork, install ImageMagick and run `python3 scripts/export_app_icon.py`
to export the appiconset (16–1024 px), sidebar image and preview. Commit the
master and its exports together.

`make dmg` builds the distribution app (no build-machine source path) and
packages it as `MLX Workbench.app` in a compressed DMG with an
`/Applications` symlink, ad-hoc signed. For a Developer ID signed,
notarized, and stapled app:

```bash
make dmg DEVELOPER_TEAM=<team id>
```

Xcode archives the build, exports it with the team's Developer ID
certificate (cloud-managed or local), uploads it to Apple's notary service
through the account signed in to Xcode, and stapler-validates the notarized
export before packaging. DMGs land in `.release/` (gitignored).

`.github/workflows/signed-dmg.yml` builds the same DMG in CI: on a published
release it attaches `mlx-workbench-<version>.dmg`. A nightly runs only when
started from the Actions tab (channel `nightly`): it replaces the `nightly`
prerelease with `mlx-workbench-nightly-<commit>.dmg` built from `main`, and
skips when `mlx-mac/`, `vendor/mlx-agent` and the `Makefile` are unchanged
since the published nightly. It signs and notarizes with an App Store Connect API key
stored as the repository secrets `ASC_KEY_ID`, `ASC_ISSUER_ID` and
`ASC_KEY_P8` (the `.p8` contents).

A signed DMG built from the release commit can also be attached to a draft
release before publication. The workflow checks its GitHub sha256 digest,
Developer ID signature, notarization ticket, version, channel, and commit
before reusing it. A mismatched candidate fails rather than being replaced.

## Boundaries

Native runtime operations go through `scripts/mlx-agent … --json`.
Python compatibility utilities delegate to the vendored engine's modules;
they do not provide an HTTP application.

## Versioning and releases

`mlx_workbench/__init__.py` (`__version__`) is the single version source of
truth. The Swift app's `MARKETING_VERSION`, the release-docs test constants,
and `CHANGELOG.md` headings are derived from it and checked by
`tests/test_version_sync.py` — never edit them by hand.

Cutting a release:

1. Record user-facing changes under `## [Unreleased]` in `CHANGELOG.md` as
   PRs land (Added / Changed / Fixed / Security).
2. `make version-bump V=x.y.z` — bumps the version everywhere and promotes
   the Unreleased section to the dated release section.
3. Run `make test`, `make docs-test`, `make pip-audit`, and `make test-swift`.
   Validate changed native workflows with their applicable acceptance
   harnesses; unit tests do not establish real-model execution.
4. Commit the bump.
5. Build and validate the tagged Developer ID signed, notarized candidate
   before publishing. The CI signing account needs Developer ID cloud-signing
   permission; an App Store Connect API key alone does not grant it.
6. Tag the validated commit, push the commit and tag, and publish the GitHub
   release. `publish-docs.yml` verifies the
   tag matches `__version__`, re-runs the test gates, and attaches the
   immutable docs archive to the release.

### Versioned docs rebuilds

`docs/mlx-workbench/v*/` is a gitignored build artifact of
`make docs-build`, not source. After editing anything under
`docs/mlx-workbench/source/`, just re-run `make docs-build`: a versioned
tree with the same file set but stale content is regenerated in place, and
`make docs-verify` then re-checks the manifest. A versioned tree holding
*unexpected files* (stray writes, a different schema) still refuses with
`dirty output` — delete `docs/mlx-workbench/v<current>/` and rebuild in that
case, which is always safe because the directory is generated.

Patch releases may correct behavior and docs without changing the subprocess
contract; bumping `vendor/mlx-agent` is a product change and gets its own
release note.
