# Development

## Layout

| Path | Contents |
|---|---|
| `mlx-mac/` | The native SwiftUI app. The Xcode project lists every source file explicitly; register new files in `project.pbxproj`. |
| `mlx_workbench/` | Python configuration and compatibility utilities, and the single version source (`__version__`) |
| `vendor/mlx-agent/` | The engine, as a git submodule pinned to a tested revision |
| `tests/` | Python unit and contract tests; `tests/fixtures/` is shared with the XCTest suite |
| `docs/mlx-workbench/source/` | These docs |
| `scripts/` | Launcher, docs build and Strata preparation scripts |

## Build and test

Set `WORKBENCH_CLONE_URL` to the HTTPS clone URL shown by the Workbench repository in Forgejo.

```bash
git clone --no-recurse-submodules "${WORKBENCH_CLONE_URL:?Set the Workbench clone URL}" mlx-workbench
cd mlx-workbench
git config --local submodule.vendor/mlx-agent.url "${WORKBENCH_CLONE_URL%/*}/mlx-agent.git"
git submodule update --init -- vendor/mlx-agent
make install
make test
make test-swift
make start
```

The pinned engine comes from the sibling `mlx-agent` repository. To migrate an existing checkout, set the Workbench remote and the local submodule URL. If the engine is already checked out, update its remote too.

```bash
git remote set-url origin "${WORKBENCH_CLONE_URL:?Set the Workbench clone URL}"
git config --local submodule.vendor/mlx-agent.url "${WORKBENCH_CLONE_URL%/*}/mlx-agent.git"
if test -e vendor/mlx-agent/.git; then
    git -C vendor/mlx-agent remote set-url origin "${WORKBENCH_CLONE_URL%/*}/mlx-agent.git"
fi
git fetch origin
git merge --ff-only origin/main  # from the local main branch
git submodule update --init -- vendor/mlx-agent
```

`make test-swift` runs the XCTest suite hosted in the app. By default, hosted tests skip launch-time live work and resolve state paths into a fresh temporary directory per test. Tests that call the engine run `mlx-agent` with the repository's `.venv` interpreter, Python 3.11 or later, which `make install` creates. Explicit real-runtime acceptance tests require their opt-in environment variables. UI tests run a separate app process.

CI runs Python and documentation tests on Ubuntu. Prefix Apple Silicon-only Python tests with `test_macos_` so `make test-macos` selects them on the same runner as XCTest.

`tests/fixtures/` is consumed by both the Python suite and the XCTest suite. A fixture change must keep both green.

### Trained adapter acceptance

Use a completed LoRA receipt and an existing MLX-LM runtime to check Run against
real local artifacts. This bounded test accepts a base smaller than 1 GB, starts
an owned loopback server, requests a short response and stops the server. It
leaves the training receipt unchanged and writes results beneath `.run/`.
It does not train a new adapter or measure quality improvement.

```bash
TEST_RUNNER_MLX_WORKBENCH_REAL_ADAPTER_RECEIPT=/absolute/path/to/completed-receipt.json \
TEST_RUNNER_MLX_WORKBENCH_PYTHON=/absolute/path/to/runtime/bin/python \
TEST_RUNNER_HF_HUB_OFFLINE=1 TEST_RUNNER_TRANSFORMERS_OFFLINE=1 \
xcodebuild -project mlx-mac/mlx-mac.xcodeproj -scheme mlx-workbench \
  -destination 'platform=macOS' \
  -only-testing:mlx-workbenchTests/TrainedAdapterRuntimeTests/testCompletedLocalAdapterServesThroughRunAndStops test
```

To check Training evaluation with the same receipt and runtime, select
`-only-testing:mlx-workbenchTests/TrainedAdapterRuntimeTests/testCompletedLocalAdapterEvaluationRetainsAndReopensRealOutputs`
instead. It previews and confirms the native base-versus-adapter comparison,
retains its outputs in an isolated workspace beneath `.run/`, and reopens the
report from evaluation history. The training receipt stays unchanged and the
report records no quality judgment.

To exercise training with a blank output field, provide a cached base smaller
than 1 GB and a dataset containing one example in each of `train.jsonl` and
`valid.jsonl`. This opt-in test previews and confirms one iteration with batch
size 1, checks the completed receipt and adapter identity, and retains its
isolated application-data tree beneath `.run/`.

```bash
TEST_RUNNER_MLX_WORKBENCH_REAL_TRAINING_REPO=publisher/model \
TEST_RUNNER_MLX_WORKBENCH_REAL_TRAINING_DATA=/absolute/path/to/dataset \
TEST_RUNNER_MLX_WORKBENCH_PYTHON=/absolute/path/to/runtime/bin/python \
TEST_RUNNER_HF_HUB_OFFLINE=1 TEST_RUNNER_TRANSFORMERS_OFFLINE=1 \
xcodebuild -project mlx-mac/mlx-mac.xcodeproj -scheme mlx-workbench \
  -destination 'platform=macOS' \
  -only-testing:mlx-workbenchTests/TrainedAdapterRuntimeTests/testBlankOutputTrainingCreatesARealAdapterInApplicationSupport test
```

## Measure a saved comparison

Use a disposable macOS account or test machine. Keep release and debug
measurements separate. Build the app in Debug and set
`MLX_WORKBENCH_VISIBLE_TIMING=1` for the app process. Save its console
output privately. The timing lines omit model IDs and prompts. Other console
output can contain private data.

Prepare two saved chat runs with four lanes, 100 prompts and distinguishable
first answers. Open Compare and alternate between the runs 32 times. Wait for
the new answer to appear before selecting the other run. Include failures in
the attempt count. Check the first answer on each selection and open the last
prompt to verify the matrix. Use a single process with no other timed actions.

```bash
python3 scripts/visible_timing.py comparison.log --comparison 32 \
  --revision "$(git rev-parse HEAD)" --date "$(date +%F)"
```

Use the build's actual revision and measurement date if they differ. The report
excludes two warmup draws and shows median, p95, worst and missed draws
against a 300 ms budget. It measures selection to first draw on the app clock.
Main-thread CPU is reported separately. A missing selection, a cancellation,
a partial CPU trace or p95 over budget prevents a pass. The report cannot
verify the selected answer. Keep that check alongside the numbers.

## Measure idle resource usage

On a test Mac, launch a build with a populated Library. Use the app's process
ID from Activity Monitor. Record the app and engine revisions, model count,
hardware and activity on the machine. Keep those conditions the same for each
build. Run each capture only after establishing its window state.

```bash
python3 scripts/native_resources.py "$APP_PID" visible --revision "$REVISION"
# Minimize Workbench before the next capture.
python3 scripts/native_resources.py "$APP_PID" minimized --revision "$REVISION"
# Restore it and switch between Serving and Library 20 times.
python3 scripts/native_resources.py "$APP_PID" recovery --revision "$REVISION"
```

The first two captures last ten minutes each. Recovery lasts one minute.
The script samples every two seconds. It never controls the window.
CPU percentages use one core as 100%. Resident memory is in KiB. The combined
peak is the largest simultaneous sum and can include shared memory more than
once. Child counts and CPU are observations of the app's descendants.
Short-lived processes can fall between samples. The script excludes independent
servers and records no command lines. Inspect the maximum interval between
samples and repeat any capture flagged for a sampling gap.

## Engine boundary

The app reaches the engine only through `scripts/mlx-agent … --json`, with argv tokens and never a shell string. Every engine call runs off the main actor, so a long call never blocks serving status. Each engine child leads its own process group; on timeout or app quit the whole group gets SIGTERM, then SIGKILL after two seconds. Work the engine detaches, such as conversion jobs and servers, runs in its own session and is not stopped.

Never start a process from view evaluation. Launch-time live work belongs in `AppHost.startLiveServices()`.

Bump the engine to a tagged release rather than tracking its `main`:

```bash
cd vendor/mlx-agent
git fetch --tags
git checkout <tag>
cd ../..
git add vendor/mlx-agent
```

An engine bump is a product change and gets its own changelog entry.

## Docs

Pages live in `docs/mlx-workbench/source/pages/`, ordered by `navigation.json`. The build stamps the product version, release tag and release commit into placeholder tokens (see `scripts/docs/lib.mjs`) and fails on any unresolved token.

```bash
make docs-test
make docs-build
make docs-verify
```

`docs/mlx-workbench/v<version>/` is a generated, ignored build output. `make docs-build` regenerates a stale tree in place and refuses a tree with unexpected files; delete it and rebuild in that case.

On a published release, `publish-docs.yml` checks that the tag matches `__version__`, runs the tests, builds and verifies the docs, attaches `mlx-workbench-docs-v<version>.tar.gz` and its checksum to the release, and dispatches the release to cavi-ai.xyz. See `docs/mlx-workbench/CONSUMER.md` for the artifact contract.

## Releases

1. Record user-facing changes under `## [Unreleased]` in `CHANGELOG.md` as they land.
2. `make version-bump V=x.y.z` updates `__version__`, the app's `MARKETING_VERSION`, the docs test constants and the changelog. `tests/test_version_sync.py` enforces the sync.
3. Run `make test`, `make docs-test`, `make pip-audit` and `make test-swift`.
4. On the clean candidate in the prepared macOS VM, run `make accept-release-e2e RUNTIME_MANIFEST=/absolute/path/runtime.json`. The manifest must name the candidate's pinned `vendor/mlx-agent` checkout.
5. Build and check the signed candidate. Attach `mlx-workbench-e2e.json` from `.run/release-e2e/` to the draft release for that commit before publishing. The signed-DMG workflow checks the commit, version, engine pin and passing test summaries before upload.

Nightly DMGs are built only when started by hand, and skip when `mlx-mac/`, `vendor/mlx-agent` and the `Makefile` are unchanged since the last nightly.

## Signed release candidates

Fresh CI builds require `DEVELOPER_ID_P12_BASE64` (a base64-encoded, password-encrypted PKCS#12 export containing the Developer ID Application certificate and private key) and `DEVELOPER_ID_P12_PASSWORD`. The workflow imports this identity into a temporary keychain, checks that it belongs to the configured team, and removes the keychain and credential files on exit. `ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_KEY_P8` authenticate notarization. A signed-in local Xcode account does not provide credentials to GitHub runners.

The archive and export use the imported certificate's SHA-1 identity with manual signing and hardened runtime. Archiving does not request development certificates or provisioning updates. Local Developer ID builds require both `DEVELOPER_TEAM=<team id>` and `DEVELOPER_ID_IDENTITY=<certificate SHA-1>`; the installed certificate must include its private key. See Apple's [code signing settings](https://developer.apple.com/documentation/xcode/build-settings-reference).

The Developer ID build staples the app before packaging it. It then signs the disk image with a separate identifier, submits it for notarization and staples the second ticket. The workflow uses the same App Store Connect API key for both submissions. Local builds can specify an existing `NOTARY_PROFILE` for the disk image instead. App export still requires its own Xcode authorization.

The Signed DMG workflow can build an unpublished **candidate** from a full commit SHA. Select `channel=candidate` when supplying `candidate_commit`; other channels reject this field before signing starts. It retains the disk image and acceptance receipt as a workflow artifact, without changing a release or tag. Release and nightly disk images pass the same acceptance check before upload.

From a clean checkout matching the candidate commit, run:

```bash
make accept-release-candidate RELEASE_DMG=/absolute/path/to/candidate.dmg
```

The check verifies the disk image signature, stapled ticket and integrity before mounting. It exercises download, digest verification and app replacement in an isolated directory, then checks the installed app’s privacy disclosures and reopens the packaged runtime sources. The gate refuses skipped tests and records the candidate digest and source commit under `.run/release-candidate/`. It does not launch model inference or install Python packages.

Run `make accept-release-contract` on a clean checkout to check compatibility with the pinned engine. It runs the Python contract suite and three Swift checks covering CLI arguments, memory policy updates and serving key files. The key check uses a private temporary file.

The native serving check selects **Reasoning → Off** when available for the temporary server. The final answer must be the single word `READY`, ignoring case and surrounding punctuation, with a normal stop within 32 tokens. A truncated response or a word found only inside a reasoning block fails the check.

Only `make accept-release-e2e` can produce the full release evidence. A missing manifest, skipped native test or changed candidate prevents it from writing that evidence.

The isolated native UI runner requires Python 3.12 in the prepared Tart VM and creates the checkout’s empty `.venv` before native tests. Packaged runtime installation acceptance keeps its separate clean-environment setup.
