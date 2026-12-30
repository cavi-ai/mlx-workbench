# Health and alerts

## Health

**Client and host setup → Open setup doctor…** opens the Clients setup doctor for missing client configs, endpoint mismatches and local model-host connections. It offers official installation guides, targeted config previews with backup and rollback, and the existing host connection editor and read-only test. Engine and model-runtime repairs remain in Health; see [Clients](clients.md).

**Health** leads with checks of the engine checkout, base Python environment, conversion tools and mlx-lm server (**Base runtime checks passed**, **Base conversion needs setup**, **Base serving needs setup**). It names missing components, with a command to copy or a link to the right setting. **Install Runtime…** runs `make install` in the engine checkout to install the base dependencies.

These checks do not establish readiness of isolated optional backends, Strata or Splash. **Model-specific runtimes → Open Serving** leads to serving preview, which checks the selected model's runtime before confirmation. A successful base check does not prove that every model can run, and a missing base component does not establish that an isolated runtime is unavailable.

Base checks use the selected Python interpreter and the same PATH order as model operations. A missing or stalled interpreter, malformed response or excessive output leaves the checks unavailable with a reason. Checks stop their processes after a 15-second probe deadline; they do not load a model.

Before a base installation, read-only prerequisite checks identify missing Command Line Tools, Python or uv. **Recheck prerequisites** refreshes them after setup. Install stays disabled until those checks pass, and confirmation rechecks them before starting `make`. Existing environment files are kept when repair is needed.

Guided installation shows the installation being run and the final
base-tool check. **Cancel installation** stops only that installer's process group;
retry stays disabled until its processes exit and the tool check finishes. The
same status and cancellation controls appear in Experiments for study-tool and video
runtime installs. Base-tool checks do not certify those optional runtimes.

Cancellation and failures retain the install log. They can leave a partially
installed environment; Workbench keeps those files and does not automatically
delete or rebuild the environment. Review **Tool check details** and **Install
log**, then explicitly retry **Install Runtime…** or the relevant Experiments install.
**Install command finished** reports the command's exit, separately from whether
conversion and base serving tools passed their checks. These checks do not load
a model or prove model-specific readiness.

**Model-specific runtimes** also lists optional MLX backend installation records, target versions and declared tasks. Health refreshes them when opened; **Refresh backends** checks again after setup. **Installed** does not mean that a model has loaded or passed verification. Other states distinguish an installation in progress, a failed install, an absent installation and an unknown engine state. Base mlx-lm checks remain above this list; Strata is separate.

Each successful check records its time. A failed refresh keeps the last result with an explicit stale label and the error; a successful retry replaces it. Changing the engine checkout clears the previous checkout's result. **Add from Hugging Face…** opens model intake, where missing dependencies keep their existing installation preview and confirmation. Opening Health or refreshing its status starts no installation, model download or generation.

For a local model with a file signature marked **Needs Runtime**, **Library → Repair runtime…** opens its backend review in Health. **Review installation…** shows the package, version, destination and download hosts. **Confirm installation** starts the install. Retry failures with a fresh review, and refresh unknown status. Built-in backends use base runtime setup.

**Return to model** rescans the library and reveals the original model with its refreshed readiness. A failed scan or changed model keeps the recovery card open with an error. Installing a backend does not verify or start the model, and this repair does not download model weights. Run and verification retain their separate checks and confirmation steps.

When the engine reports an installation log, **View installation log…** opens a read-only excerpt with the recorded path and start time. It reads up to the last 64 KiB and shows up to 80 lines, with a label when output is shortened. Empty and unreadable logs have explicit messages; links and special files are refused. Viewing a log never retries an installation. Close the log and choose **Review installation…** for a fresh preview before another attempt. Changing the model or engine discards the previous excerpt.

It also counts verified models whose verification still matches this environment, and lists model health findings from the engine's `doctor models` scan:

| Finding | Meaning |
|---|---|
| Incomplete download | A Hugging Face cache entry flagged by Doctor. Workbench inspects each entry locally to distinguish intact revision-pinned downloads (safe to keep), stale attempts that already have a complete copy in Library, and partial or broken downloads, showing disk size and direct **Reveal**, **Show in Library**, **Re-download…** and **Move to Trash…** actions (plus batch cleanup to macOS Trash and a direct link to [Disk space](reclaim.md)) |
| Client config names a missing model | A wired client points at a model that is gone |
| Wired file changed after wiring | A client config differs from what the wiring wrote |
| Wired file missing | A client config the wiring wrote no longer exists |
| Port claimed by two runtimes | Two servers report the same port |

**Setup Assistant…** reopens the first-launch assistant: a four-step sheet over the same engine, runtime and model-folder checks. **Review setup** summarizes the current base checks and links back to any engine or runtime step that needs attention. **Scan my library** is offered when those checks pass; otherwise **Finish for now** closes the review without claiming readiness or starting a scan. Finishing either way is remembered. **Skip setup** leaves it unfinished, so it returns on the next launch. Model-specific readiness remains separate from these base checks.

Doctor checks explicit client configuration files and Workbench’s receipt directory. It does not walk the app’s inherited working directory. Hugging Face cache checks use a selected cache location; excluding an unselected cache requires an engine that supports scoped Doctor checks. Health explains when an engine update is needed. Missing-model findings are not inferred from a cache that was excluded.

## Activity recovery

When Activity cannot read conversion, queue or server status, the error offers
**Retry status** and **Open Health**. Activity also shows study and training
status errors when it has a job to track. Open **Experiments** or **Training**
to check setup and discovery for those workflows. Retry reads only the affected source and refreshes its existing
records without resubmitting jobs. Normal conversion-completion reconciliation,
including its fresh scan and verification gate, still applies. Repeated retries are disabled while
the read is in progress. Health opens the existing engine and runtime checks;
installation still requires its separate confirmation.

Activity shows active inference and the latest completed inference above older
inference history. Choose **Open result** on a completed task to read its
transcript, play or preview its output, or export the result for that task.
Clicking a task in the toolbar opens its row in Activity.

Activity also shows in-flight work and recent conversions. Older conversion,
training and study records are available in their history sections. While
Workbench runs, active conversions are checked every five seconds from any
page. After a failed read, the last known state stays visible and checks
continue every 20 seconds until one succeeds. Use **Refresh** in Activity to
check at once.

Previously loaded jobs remain visible when a status read fails. Those records
may have changed since the last successful read. A successful retry replaces
the relevant status and clears its read error; it does not turn a failed job
into a successful one.

Failed training jobs offer **View log** when a log path was recorded, alongside
**Review training setup**. The latter opens Training without changing its draft
or submitting a job. Correct the inputs, use **Check setup**, then preview and
confirm a new run explicitly. Study jobs retain their existing Experiments controls;
conversion retry retains its preview and confirmation boundary.

Activity's log window reads only a bounded tail of a regular file in the
background: at most 64 KiB and 80 lines. Larger logs are labeled truncated.
Empty, missing, linked or non-regular log files are reported separately from job
status. Opening a log never restarts work.

## Watch alerts

With **Settings → Advisors → Watch & regression alerts** on, the app checks two kinds of change and shows them under **Watch alerts** on Overview:

- **Upstream changes.** The engine's `watch diff` digests changes to the Hugging Face repositories your models came from. The first successful check sets a baseline without an alert.
- **Environment drift.** A macOS or MLX change makes verified models stale. The alert offers **Re-verify** to run the quality gate again for those models.

Watch checks only the selected Hugging Face cache, existing downloads recorded in the managed model folder, known client configuration files and runtime inventories. It never searches the app’s working directory. Changing the scope establishes new ownership evidence before reporting a missing model.

Overview shows the last successful upstream check and offers **Check now**. An unavailable check keeps the last successful time and existing alerts, and retries automatically after an hour while Watch is enabled. A check time without a recorded upstream result is not treated as proof of a successful upstream check. Network failures do not send notifications.

Alerts are deduplicated. **Snooze**, **Snooze 7 days** and **Mute** persist across launches.
New alerts appear and send notifications after their batch is saved. Saving runs
in the background; a failed save keeps the previous alerts and shows a storage
error. A later check retries unsaved findings.

### Review a model update

An alert names the repository and offers **Review update** for changes to a tracked repository. A related upload offers **Add from Hugging Face** as a separate model; it is not assumed to replace your current version.

Choose the previous local installation, then review its recorded revision, the new immutable revision, download destination and endpoints to switch. Unrecorded local sources are hidden until **Include models without a recorded repository source** is enabled. Linking one requires explicit repository confirmation; its previous revision remains unknown.

Ready MLX models and selected GGUF files download directly. Converted models keep their conversion inside this review: choose a supported bit width, the exact GGUF file and any required vision projector. Recipe bases and required components show their pinned revisions and managed locations. Source downloads, required Hugging Face components and HTTP support assets stay under the configured model output root; existing provider caches remain in place.

**Download source for preparation** downloads the pinned inputs, then stops at a local preparation review. Confirm the converter, bit width, source and separate output folder before conversion enters the durable queue. A missing optional converter has its own package, version, location and download-host review; installation returns to the conversion review. Before conversion launches, **Review preparation settings** can change the bit width while retaining the downloaded inputs, then presents a fresh conversion plan. Completed output requires a successful process-completion receipt and fresh verification before endpoints switch. Strata endpoints receive new profiles with the same reviewed options and fresh profile verification. Ports, load modes and memory policies are retained; source-bound acceleration settings require a new preview.

**Move the previous version to Quarantine after the update** is off by default. Its review names the exact file or folder being moved, including a managed GGUF bundle's declared companions. Cleanup rechecks file identity and current serving ownership. Shared provider caches stay in place.

Failed or interrupted updates keep the previous files and alert. **Continue saved update** rechecks files, receipts and endpoints, reconnects matching downloads or queued conversions, and returns to preparation confirmation when needed. It does not repeat a completed endpoint switch. **Review failed staging files…** offers a separate review of terminal failed downloads or conversion output; confirmation moves those exact files to recoverable Quarantine before retrying. Running jobs cannot be moved through recovery. Restarting Workbench never automatically repeats an update or cleanup. Opening or cancelling a review does not dismiss the alert.

## App diagnostics

Health updates the diagnostics count as failures are recorded. **Health → Copy diagnostics** copies the newest 200 failures the app recorded since it started: client config restores, quarantine moves, endpoint starts, endpoint fleet saves, key file writes and settings saves. Each line holds the time, the area and the message, newest first. The home folder is shown as `~`. Entries never contain keys, prompts or model output.

The same entries go to the macOS unified log under the app's bundle identifier, `com.cavi.mlxworkbench`:

```bash
log show --last 1h --predicate 'subsystem == "com.cavi.mlxworkbench"'
```
