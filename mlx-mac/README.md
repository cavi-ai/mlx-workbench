# mlx-mac — native macOS app

Native SwiftUI front end for the mlx-agent model lifecycle on Apple Silicon.
It talks to the same pinned `vendor/mlx-agent` CLI as the web workbench —
argv tokens, preview/confirm hashes, receipts as the process authority — and
adds a lifecycle layer on top (verification, measurement, wiring, hygiene).

## Requirements

- macOS on Apple Silicon, Xcode installed
- The Python runtime from the repo root: `make install` (conversion and
  serving packages live in the project `.venv`)

## Build, run, test

```bash
make build-swift    # Release build into $(MLX_SWIFT_DD) (default /tmp/mlx-mac-build)
make run-swift      # build + open the app
make test-swift     # XCTest unit suite
```

`MLX_SWIFT_DD` overrides the derived-data path. UI tests that exercise real
local models live behind the `mlx-workbench-real-data-e2e` scheme and require
runtime values (`TASK6_*` environment or manifest) — they are not part of the
default test action.

## Isolated native UI tests

Native UI automation runs inside a disposable macOS Tart VM. The UI test
classes reject physical-host execution before creating fixtures or launching
the app. The VM must have Xcode, the Tart guest agent and a logged-in graphical
session belonging to its non-root test user.

Prepare one local base VM named `workbench` using the
[Tart setup guide](https://tart.run/quick-start/), then run:

```bash
make test-native-ui
```

Install Tart on `PATH` or in `/Applications/Tart.app` to share the executable
across checkouts. Every checkout clones the same base VM from Tart's shared
storage (`TART_HOME`, default `~/.tart`), and each run deletes its clone when
it ends.

`scripts/native_ui_vm.py` also accepts `--base-vm`, `--tart`, `--vm-home` and
an optional `--baseline-app` for matched before/after captures. Provisioning is
explicit; the test command never downloads an image implicitly.

Use `--desktop-size 1024x768` to check a smaller desktop; the default is
`1440x1000`; `2048x1280` supports wide-window checks. The runner configures and validates the guest's logical display
size before launching XCUITest, and records it with the run's evidence.

Each run clones the prepared base, snapshots the current source and records
file hashes. The VM receives a read-only source share and a separate artifact
share. It opens no host window, shares no clipboard or audio, and uses host-only
networking. Appearance changes, app launches and window resizing happen only
inside the guest. Completion, failure and interruption stop and delete only
that run's clone; the base VM remains available.

The runner runs the native unit suite. With `--ui-test`, it builds the UI
runner and executes the named UI tests. Before testing, it verifies console ownership, the Aqua session and actual
foreground activation through Launch Services inside the guest.
It stops at the first failed gate, rejects zero-test or skipped UI results, and
preserves logs, result bundles, source hashes and screenshots under
`.build/native-ui/runs/<run-id>/output`.

Temporary source, baseline-app and runtime-payload copies are removed after VM
teardown, including failed or interrupted runs. Recorded source hashes remain
in `output/source-manifest.json`. Completed artifacts are retained for at most
five runs within a 2 GiB budget, newest first; the newest run is always kept
even if it alone exceeds the budget. Active runs and runs with unresolved VM
teardown are protected. Create a `.keep` file in a run directory to preserve
its evidence outside that budget; remove it to restore normal retention.
Referenced `--unit-evidence` is protected while its consuming run is active.
Preview cleanup with `python3 scripts/native_ui_vm.py --prune-only --dry-run`;
omit `--dry-run` to apply retention without starting a VM. Both commands emit
JSON listing each run's disposition and file sizes, including pinned, active,
unmanaged and retained runs. The preview takes coordination locks but never
removes evidence. Byte totals are sums of file sizes, not a promise of physical
disk space freed. Concurrent cleanup reports `busy` and exits with status 3.
Only directories registered by this runner are eligible; older unregistered
artifacts, model files and prepared base VMs are untouched.

`--preflight-only` checks the guest without running tests. `--unit-test` runs
one named XCTest for diagnosis; its result is not full-suite acceptance.
`--ui-test` builds and runs named UI tests without the complete unit gate;
repeat the option for each exact test identifier. This lets specific interaction
or layout failures be diagnosed first. A focused
result does not replace the default command's complete gates.

Add `--with-unit-tests` to run the complete unit gate before a selected UI
test. A focused test can also use `--baseline-app`: the runner executes the
same test against the preserved app and current build, setting
`MLX_WORKBENCH_CAPTURE_STAGE` to `before` or `after`. Tests may use the before
stage for captures while keeping current behavior assertions in the after
stage. Each stage must execute its selected test without failures or skips.

Real-model acceptance requires its explicit runtime manifest and a separately
provisioned compatible runtime; it is not selected by `make test-native-ui`.

## Opt-in packaged runtime installation

This acceptance test allows real Python and package downloads inside the
disposable VM. Supply an existing Apple Silicon uv executable; the runner
copies and hashes it without changing the host installation:

```bash
make prepare-runtime-bundle
python3 scripts/native_ui_vm.py \
  --runtime-bundle .run/bundled-runtime \
  --runtime-install-uv /absolute/path/to/uv \
  --ui-test mlx-workbenchUITests/SetupAssistantUITests/testPackagedRuntimeInstallsFromCleanSetup \
  --with-unit-tests
```

Only this explicit installation option enables shared NAT networking for
downloads; ordinary native UI runs keep their host-only network. The VM stages
uv in its user-local tool directory before starting XCUITest.

The UI test uses a distribution-mode Debug build with source-checkout fallback
disabled. It prepares the packaged engine, checks that cancelling installation
creates no environment, then confirms installation through Setup Assistant.
Python storage and package caches start empty in an isolated test home. The
test checks the installed Python version, pinned packages, engine selection and
base conversion/serving checks. It rejects an environment created in the build
checkout. Build hashes, installed-package evidence, logs and screenshots stay
with the run's output. No model is downloaded, converted or served by this test.

To exercise the app copied from a Release disk image, first run `make dmg`, then
add `--runtime-install-dmg .release/mlx-workbench-<version>.dmg` to the command
above. The image must be built from the current revision and contain the same
runtime payload. The VM mounts it read-only, copies **MLX Workbench.app** into
its Applications folder and runs the installation case against that app. The
test records the running executable's identity; the runner verifies the app's
signature and unchanged contents before and after setup. This also supports
an existing Developer ID image, but an ad-hoc image does not prove notarization
or Gatekeeper acceptance. The prepared base must not contain Workbench.

## Opt-in GGUF-to-Run acceptance

The existing native real-data harness can be launched through one guarded
Make target inside the provisioned guest. Physical-host execution is rejected
before the UI harness launches the app:

```bash
make accept-native-gguf RUNTIME_MANIFEST=/absolute/path/to/runtime.json
```

`RUNTIME_MANIFEST` is mandatory and must be an absolute path. The target runs
only `GGUFToRunRealDataUITests.testRealGGUFToRunningMLXGoldenPath`; neither
`make test` nor `make test-swift` selects it. The harness may convert the named
GGUF, reuse an equivalent existing MLX output, and briefly start a local model
server. Use a deliberately selected disposable or otherwise approved source,
not an arbitrary model library entry.

The manifest is a strict JSON object with these fields and no additional
keys:

```json
{
  "source_path": "/absolute/path/to/models/example-Q4_K_M.gguf",
  "model_query": "example-Q4_K_M",
  "agent_home": "/absolute/path/to/mlx-agent",
  "config_path": "/absolute/path/to/mlx-workbench-config.json",
  "evidence_root": "/absolute/path/to/acceptance-evidence"
}
```

Prerequisites and preflight constraints:

- Apple Silicon macOS with Xcode's `xcodebuild` on `PATH`.
- The repository's conversion/serving runtime installed with `make install`.
- `source_path` is an existing regular `.gguf` smaller than 29 GB and resolves
  beneath one of the config's explicit, non-empty `gguf_roots` entries.
- `agent_home/scripts/mlx-agent` exists and is executable.
- If the config sets `mlx_agent_path`, it resolves to the same checkout as
  `agent_home`; divergent runtime identities are rejected before Xcode starts.
- `config_path` contains a JSON object whose `host` is `127.0.0.1`,
  `localhost`, or `::1` (an omitted or empty host uses `127.0.0.1`).
- `evidence_root` is absolute and outside every configured GGUF root.

The runner creates and prints a unique
`<evidence_root>/native-gguf-<UTC timestamp>-<pid>/` directory before invoking
Xcode. It contains `xcodebuild.log`, `result.xcresult` when Xcode produces one,
`DerivedData/`, screenshots and `ui-observations.log` from the harness, and an
atomic `outcome.json` summary. Existing evidence directories are never reused.

Failure classification:

| Exit | Classification | Meaning and evidence |
| --- | --- | --- |
| 2 | `manifest-invalid` | The manifest or referenced local inputs failed preflight. No run directory is promised because `evidence_root` was not trusted. |
| 3 | `prerequisite-unavailable` | The validated runtime cannot launch on this host. `outcome.json` records the reason. |
| 4 | `acceptance-failed` | Xcode launched but its test action failed. Use `xcodebuild.log` and `result.xcresult` to distinguish a product assertion, local model/runtime failure, or Xcode/build infrastructure failure. |
| 0 | `passed` | This manifest's configured real-data path passed; it does not certify other local models. |

The wrapper does not call conversion or serve commands itself. The UI harness
still previews each conversion and serve plan, confirms with the returned
preview hash, reconciles process state from mlx-agent receipts, binds serving
to loopback through the native app, and stops only the exact server receipt it
created. It does not delete or quarantine model data.

## Feature map

| Surface | What it does |
| --- | --- |
| **Home** | One concrete next action derived from workflow state, library evidence, watch alerts, and disk pressure |
| **Library** | Scanned GGUF/MLX inventory with readiness, signatures, and per-model details (verification status, lineage) |
| **Discover** | Hub candidates by role via the agent's scout |
| **Prepare** | Preview/confirm conversion; completed outputs pass through the **Conversion Quality Gate** (canary suite on an ephemeral loopback server) before they are marked verified |
| **Run** | Preview/confirm serving with a live **memory-fit verdict** (fits/tight/won't-fit + suggested context); hosts the **Always-on Endpoint** card and compact JIT memory controls |
| **Compare** | Start with the last served model and nearby alternatives; compare task outcomes, speed, latency, disk size, and estimated memory fit. Replay built-in or personal prompt sets, review outputs, import local workflow reports, and export agent-readable evidence. Using the fastest variant remains a reviewed preference/endpoint action; speed alone does not establish quality or justify reclaim. |
| **Activity** | Conversion receipts, log tails, server table |
| **Duplicates** | Duplicate groups plus the **Disk Pressure Advisor** (stale / superseded / cross-root reclaim via batched quarantine; HF-cache prune via doctor) |
| **Wire** | mlx-agent wiring plus **cross-client wiring** (opencode, Continue, Zed, Aider — atomic writes with backup and rollback; LM Studio/Ollama advisory) |
| **Menu bar** | Endpoint state and start/stop at a glance |

## Local model reuse and source cleanup

Run and Compare serve the selected local directory, including its exact Hugging
Face cache revision. Intake reuses ready cached models or matching completed
conversions before fetching. Conversion receives the downloaded checkpoint path
and runs offline, so it cannot silently download a second source copy.

Prepare enables **Move original source to Trash after verification** for new
conversions. Confirm conversion captures that choice. A failed, unavailable or
skipped verification keeps the source. Cleanup also keeps active/preferred
sources, other cache revisions, shared blobs and outputs changed since
verification. If cleanup cannot safely proceed, the source remains and Prepare
shows the reason. For older verified conversions, use **Preview source cleanup**
and review the paths before moving originals to Trash. Recovery locations are
recorded in `source-cleanup.json` in Application Support. Duplicates also offers
**Check originals** for verified conversions and a compact cleanup history with
**Reveal in Trash** and **Review restore**. Restore previews the exact paths,
refuses existing destinations and changed Trash items, and restores cache blobs
before their references. Older history is labeled without invented dates or
file identities; its preview describes the current Trash item. Disk space is
released when you empty Trash.

## JIT endpoint memory management

Run's JIT endpoint cards offer **Memory management** controls for idle unload,
**Keep loaded after use**, and a reserve before loading. New endpoints default
to 10 idle minutes and a 2 GB reserve; existing endpoint policies stay unchanged
until configured. Settings save before they apply to the live gateway, without
restarting it. Active streams prevent unload. Keep loaded takes effect after the
first request and still permits manual unload. Headroom checks estimate weights,
runtime allowance and reserve; unavailable readings block loading and show the
reason. Other processes, concurrent loads and growing contexts can change actual
use after the check.

## Compare decisions and workflow evidence

Lettered lanes lead the Compare tab, with each prompt's outputs below them; the output diff and machine/workflow details start collapsed.
The compact **Champions** trophy menu links to task-specific speed, reviewed-quality,
and first-token winners from the latest complete comparison cohort. Every entrant
must still be available with its measured model signature and this Mac's environment;
ties share the award, and incomplete quality reviews do not establish a quality champion.

Search and the Family/Disk size filters narrow the model menus. Family uses
readable name-based series labels (not architecture classifications); disk size
uses the scanned file footprint in decimal GB, not runtime memory. Group by can
organize choices by family, reported parameter size,
disk footprint (decimal GB), or name. Unknown sizes stay explicit. Selections
outside the filters remain available in their own menu section; Clear restores
all choices, and changing comparison mode resets the filters.

Compare starts with the most recently **intentionally served** compatible
model. Verification and benchmark runs do not change that default. When
that model is unavailable, Compare uses the Library selection, a previous
comparison model, or a deterministic available model. Alternatives with
comparable local measurements are suggested first; family and disk-size
fallbacks are labeled unmeasured. Manual choices survive inventory updates.
Changing modes selects models eligible for the new mode. The workload picker
starts from an available recent comparison set; benchmark proximity refers
to the selected workload.

The decision panel separates measured speed and latency from human task
reviews and estimated memory fit. Choose a context size and refresh the
memory capture to evaluate current headroom with the configured safety
reserve. The chat-serving estimator does not model image, speech, or video
pipelines; their fit stays unknown, with recorded peak memory shown as dated
evidence when available. Unified-memory fit is an estimate, not a measurement
of GPU load or a guarantee against swapping. A task review uses this explicit rubric:
1 unusable, 2 major corrections, 3 usable with corrections, 4 minor
corrections, 5 meets the task without corrections. Unreviewed stays unknown;
tool-call argument validation is a limited check, not general answer quality.

Use **Workflow reports and agent evidence** to get a capture request,
explicitly import a local report, or export agent evidence. Choose Claude,
OpenClaw, OpenCode or Custom and a ready local model, then copy or save the
request for your agent. Requests contain known model and environment identities
at capture time; unavailable identities and required measurements remain null. The producer
must establish that the task used those exact identities, fill `reportDraft`
from its measured receipts, establish unknown identities from the actual run,
and save that object as the report JSON. Unconfirmed identity remains explicit
at import and cannot establish current replacement advice. The
request itself is not importable evidence, and its context must never be used
to relabel an older run. Missing metrics remain unknown.

**Workflow performance** charts appear above the setup card once imported workflow evidence has a cohort to chart. Select a
harness/task cohort, then use the compact **Chart** menu for total runtime,
the inference/tool/queue timing breakdown, recorded task quality or measured
peak memory. Cohorts keep configurations,
sample counts and task roles separate, using the newest observation per model
and matching current model/environment identities. A missing configuration
or changed identity stays visible in collapsed source evidence but is not
charted. Incomplete timing components show a total-duration **Breakdown unknown**
bar; measured zero durations remain zero. Quality charts require a shared rubric;
missing or different rubrics block the comparison. Missing scores and memory
measurements appear as **unknown**, never zero or an estimated value. Peak memory
uses recorded bytes (decimal GB), with each report's capture date alongside its
bar. These observations do not establish current memory fit, quality for other
tasks, or GPU/disk/network bottlenecks.

**Quality vs runtime** plots paired task scores and total seconds from the same
report and shared rubric. Upper-left points combine higher recorded quality with
shorter runtime. Click a point or choose **Inspect model** (including overlapping
points) to see its recorded peak memory and capture date. **Use model…** opens
the existing role-preference review and optional endpoint switch after refreshing
model identity, task evidence and live headroom. Selecting a point applies nothing.

Use **Compare these models** to load a workflow cohort's current, ready models
into the selected comparison mode. Your prompt set stays selected; choose
appropriate prompts and start the local comparison yourself. This does not
replay the external harness. Changed evidence is re-checked when clicked,
and stale, unavailable or incompatible models are excluded. The action is
disabled during a run or when more than four models qualify; select a subset
manually in the model slots for larger cohorts.

Import reads and validates the report off the main actor, then previews new
records, identical duplicates, dates, timings, source and model/environment
identity status before saving. Historical or unmatched observations can be
saved for reference; they cannot establish current replacement advice. A
conflicting record ID or changed saved evidence blocks the import. Cancel
leaves the evidence store untouched. The interchange supports reports
produced for Claude, OpenClaw, OpenCode, and custom workflows; it does not
automatically inspect those clients' session logs. **Import OpenCode prompts**
remains a separate read-only import for replaying your actual prompts.

**Model guidance** reviews task-specific choices and can copy or save the
agent evidence JSON. It separates reviewed quality, measured performance and
first-token leaders, preserving ties. Quality-first choices include only
estimated fits at captured headroom, require shared reviews for every
comparable entrant, and exclude tight or unknown fits. Workflow duration
comparisons require the same harness, workload, configuration and sample
count; quality additionally requires the same rubric. Newer observations
replace older guidance within a cohort, including missing reviews and changed
identities. Missing evidence and excluded models remain explicit.

**Use model…** beside a serving model's task leaders opens a compact review
of the selected model, preferred role, current memory fit and optional
always-on endpoint. Tied leaders remain explicit choices. Review and confirm
both refresh Library, environment and headroom; changed identities or task
evidence require a new review. Saving the preference does not require a fit
or verification. The optional endpoint action requires a verified model and
an estimated fit, preserves its reviewed port, and uses the existing serve
preview/confirm boundary. The context token count is an estimate, not an
endpoint setting. A preference is reported saved only after its durable write
succeeds; any subsequent endpoint problem is reported separately. JSON exports
remain advisory, and client wiring and reclaim keep their own reviews.

After a successful **Use model** action, **Wire into clients…** opens Clients
with the chosen running endpoint selected. A matching always-on endpoint keeps
its port; otherwise multiple matches require an explicit choice. Local model
directories are supported and client configs retain the full served model
identity, including an absolute path when serving locally. Clients refreshes
status on entry and before preview, then rechecks the server's model, port and
process identity before confirmation. Stopped/replaced servers or unavailable
status block writes; file drift checks, backups and rollback remain in place.

After client wiring, **Measure this workflow…** opens a capture request for
the wired model and loopback endpoint. It rechecks the server first and includes
only clients whose config writes succeeded. OpenCode wiring prefills OpenCode;
other clients start as Custom, with the harness still selectable. A repository
server must match one ready local revision; ambiguous revisions require serving
the chosen local directory. Rolled-back wiring cannot start this handoff.

Copy or save the request, run the task in that client, then use **Review report
in Compare…** to select the producer's measured report. Compare shows the
existing import review directly, keeping its charts first. Config writes do
not prove which endpoint a task used: the producer must establish that from the
run. Wiring timestamps and transaction IDs never become run measurements or
source receipts. Unknown metrics stay unknown, and quality still requires a
human review.

Workflow JSON uses an object with `schemaVersion: 1` and a `records` array.
Each record requires:

| Field | Meaning |
| --- | --- |
| `id` | UUID identifying the observation; repeating an identical record is harmless, conflicting reuse is rejected |
| `harness` | `claude`, `openclaw`, `opencode`, or `custom` |
| `workloadID` | Stable identity of the task being measured |
| `modelPath`, `modelSignature` | Absolute model path and exact recorded model signature |
| `environmentFingerprint` | Environment recorded when the measurement happened |
| `measuredAt` | ISO-8601 timestamp |
| `sampleCount` | Positive number of observations represented |
| `totalSeconds` | Positive total elapsed duration in seconds |
| `source` | Receipt or session identifier establishing provenance; omit secrets and transcripts |

Optional fields are `useCase` (`coding`, `general_chat`, `reasoning`, or
`vision`), `inferenceSeconds`, `toolSeconds`, `queueSeconds`,
`timeToFirstTokenSeconds`, `tokensPerSecond`, `qualityScore` (1–5),
`rubricID`, `configurationFingerprint`, `peakMemoryBytes`, and
`availableMemoryBytes`. Quality requires a rubric shared by the compared
records. A configuration fingerprint identifies the exact workload and
settings, including prompts, tools, context, and generation parameters;
records without matching configuration fingerprints cannot establish
supersession. All durations are seconds and memory quantities are bytes.
Inference, tool, and queue durations must be disjoint additive components
whose sum does not exceed the total. When all three are supplied, the
remainder is labeled unattributed time; it does not identify a GPU, disk,
or client bottleneck. Missing fields remain unknown.

Imports are bounded to 4 MiB and the saved store to 2,000 records. Invalid
metrics or conflicting observation IDs reject the import without replacing
the saved evidence. Timestamps may include fractional seconds.

Copy identity and environment values from an evidence export only for new
measurements performed against that exact model and environment. Never
replace an old observation's fingerprint with the current one. The saved
template contains no measurements. Imports stay local in a separate
`workflow-evidence.json` store beside the other native evidence stores;
they do not modify shared `config.json` or client configurations.

Agent exports provide local model identity, machine and memory context,
recorded comparison/workflow evidence, task reviews, and advisory reclaim
reasons. An agent must treat missing or stale evidence as a reason to
measure or review, rather than infer a quality winner. Task-scoped reclaim
suggestions require matching evidence with no worse reviewed quality,
speed, latency, estimated memory, or disk requirements and a concrete
advantage. They remain review-only because a model may still serve another
task. Active, endpoint-configured, and preferred models are protected;
existing file moves retain their preview/confirm flow.

Replacement chains group reviewed alternatives under a terminal keeper from
one complete comparison or a matching harness/workload/configuration/rubric
cohort. They never bridge separate tasks, and the newest evidence for a task
supersedes older advice. The cards show quality, speed, first-token latency and
disk size; agent exports include structured `replacementChains`. A retained
keeper is excluded from generic stale-file advice. Exact duplicate advice
requires a named keeper and authoritative redundant paths; variant groups
remain informational.

Quarantine lists current files with **Put back** and **Move to Trash** actions,
including older entries via **Show all files**. Trash confirmation previews
the selected file and its current size, then rechecks file identity, timestamps,
ledger membership and the quarantine directory before using native macOS
Trash. Symlinks, directories, the ledger and files outside quarantine are
refused; there is no permanent-delete fallback. The ledger retains the record
with `deleted_at`, matching the web contract. Space is freed when Trash is
emptied in Finder, not when a file enters quarantine.

## Design rules

- Everything mutating is previewed, hashed, and confirmed; intent drift
  between preview and confirm is refused.
- mlx-agent receipts are the authority for process state; app-side state
  reconciles against them.
- Verification reports and benchmark evidence are keyed to exact file
  signatures — stale evidence is marked, never silently trusted.
- Quarantine moves; nothing deletes.
- The endpoint and probes bind loopback only.

Feature specs and the packaging rationale live in `docs/premium/`.

### Visible interaction timings

Use a disposable macOS VM with an active desktop, the Debug app and a working
checkout engine. Set up two distinct inventory entries named `canaryalpha` and
`canarybeta` in an isolated Library. Finish setup, select Library, clear filters
and quit. Launch the Debug executable in that guest with
`MLX_WORKBENCH_VISIBLE_TIMING=1 MLX_WORKBENCH_TIMING_DRIVE=1` and capture stdout.
Leave route preferences writable. The driver uses the search field editor and
Go menu inside the app. It never starts inference. It records the event, state
publication and first visible matching row or Serving surface draw. That last
timestamp does not measure screen compositing or endpoint readiness. On each
round trip the driver checks that Library releases its editor while hidden and
preserves the query and selection on return.

After `WB_FINISHED`, run
`python3 scripts/visible_timing.py app.log --revision "$(git rev-parse HEAD)" --date "$(date -u +%F)"`.
Keep the log, build configuration, guest resources and inventory size with the
summary. Compare like configurations only. The checker drops two warmups per
condition and requires 30 further draws. Cancellations, missing data and p95
above 100 ms for search or 150 ms for Serving fail the check.

For builds that emit `WB_CPU` records, the summary also reports
`main_thread_cpu_ms` over the same draws. This counts CPU time on the main
thread between input and draw, excluding background work and waits. Use it to
investigate rendering costs. The budgets always use elapsed time.

### Library refresh timings

In an isolated macOS guest, use Debug or add `LIBRARY_REFRESH_TIMING` to the
Release build's active Swift compilation conditions. Launch the executable with
`MLX_WORKBENCH_REFRESH_TIMING=1` and capture stdout for one window. Open Library,
wait for the first inventory and press **Refresh**. Wait for the table to settle
before the next refresh. Leave the route and filters in place during each scan.
Run `python3 scripts/visible_timing.py app.log --refresh --revision "$(git rev-parse HEAD)" --date "$(date -u +%F)"`.

The report lists each attempt in milliseconds, including the initial scan. Compare
startup and manual refreshes separately with the same engine, roots and build
settings. The intervals add up to the time from scan start through the first
visible draw of the Library content for that scan. Screen compositing is outside
this interval.

- **prepare** covers root checks and dispatch to the engine.
- **engine** covers the worker request through the raw response, including queueing,
  discovery, serialization and any fallback CLI launch.
- **decode** covers response validation, decoding and return to the scan.
- **snapshot** covers exclusion checks, metadata, signatures and grouping.
- **index** builds model identities, lookups, sidebar counts and Serving choices.
- **publish** covers publishing the indexed snapshot and scheduling the view update.
- **projection** builds the search index, footer and filtered rows.
- **draw** runs from publishing the rows to the first visible content draw.

A cancelled scan or an incomplete sequence fails the check. The trace contains
timing markers only. Keep application logs private because other messages can
include local paths.
