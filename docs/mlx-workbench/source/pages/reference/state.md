# State and files

## App state

The app keeps its records in `~/Library/Application Support/mlx-workbench`. JSON stores replace their files atomically. Workflow, verification and comparison archives use transactional SQLite records. Stores refuse a symbolic link in place of the file.

History loads and saves run in the background. The toolbar shows workflow history progress; conversion and verification wait for their required state to be saved before proceeding.
Usage stamps and Watch state also load and save in the background. Usage updates
retain the last serving timestamp when a later verification or comparison records
use. Failed writes preserve the saved file. Current usage observations remain
available until quit, with a warning in Overview and Disk space when they could not
be saved.

| File | Holds |
|---|---|
| `model-workflows.json.sqlite` | Conversion workflows and their lifecycle state |
| `verification-reports.json.sqlite` | Quality gate verdicts |
| `comparison-runs.json.sqlite` | Native comparison runs, indexed history entries, prompt snapshots, samples and quality reviews |
| `hosted-comparison-runs.json.sqlite` | Hosted comparison runs, captured conditions and submitted workflow evidence |
| `prompt-sets.json` | Saved prompt sets |
| `use-sessions.json.sqlite` | Conversation text, partial replies, drafts, server identities and task workspace selections; navigation loads summaries |
| `use-defaults.json` | Request defaults and the selected work session |
| `serving-profiles.json` | Saved serving profiles and their verification |
| `model-defaults.json` | Per-model serving defaults: inference settings, memory policy, load on request, Splash preset and serving profile id. An endpoint slot's `overrides` lists the fields it sets itself; every other field follows the model's defaults. A slot without `overrides` (every endpoint saved by an earlier release) keeps all of its own values. A record also holds `profiles`: named settings sets (`id`, `name`, `settings` with the same fields as `defaults`); files without `profiles` load with none, and a record may hold profiles without `defaults` |
| `endpoint-fleet.json` | Always-on endpoints (up to 16) and their memory policies; the Workbench API port and key digest. A slot's `role` is one of `embedding` (8091), `general` (8092), `vision` (8093), `reasoning` (8094), `coding` (8095), `classification` (8096), `image` (8097), `mesh` (8098), `voice` (8099), `transcription` (8100), `music` (8101), `video` (8102); the port is the role's canonical port when no slot holds the role. A file that cannot be read stays in place until **Set aside and start empty** in Serving renames it to `endpoint-fleet.unreadable-<yyyyMMdd-HHmmss>.json` (UTC) in the same folder |
| `task-endpoints.json` | Typed task endpoint origins, verified job identities and unresolved-submission blocks; contains no API keys or model weights |
| `recommendation-preferences.json` | Preferred model per use case |
| `usage-stamps.json` | When each model was last served, verified or benchmarked |
| `wiring-transactions.json` | Client wiring transactions, with the backup locations used for rollback |
| `source-cleanup.json` | Original sources moved to the Trash after verification, with restore metadata |
| `watch-state.json`, `watch-alerts.json` | Watch baselines, alerts, snooze and mute state |
| `managed-models.json` | Completed managed downloads and prepared outputs with repository, immutable revision, source selection, file identity and conversion evidence |
| `model-updates.json` | Confirmed update reviews, pinned source and preparation receipts, endpoint captures and durable progress; interrupted operations require explicit continuation |
| `workflow-evidence.json` | Imported workflow reports |

| Folder | Holds |
|---|---|
| `comparison-outputs/<run-id>/` | Comparison inputs and outputs; the 10 newest media runs keep their files |
| `prompt-set-inputs/<uuid>/` | Input files owned by saved prompt sets |
| `use-inputs/` | Verified PNG and JPEG chat inputs, addressed by content digest |
| `runtimes/<manifest-sha256>/` | Prepared bundled engine sources and their explicitly installed Python environment; existing versions are retained |

Existing `model-workflows.json`, `verification-reports.json`, `comparison-runs.json` and `hosted-comparison-runs.json` arrays migrate once into their SQLite archives. Migration validates every record in one transaction and leaves the original JSON files untouched as backups. Later edits use the archives; editing a backup does not update current history. Preserve the archives when backing up or moving app state.

`endpoint-config.json` from earlier releases is migrated once into `endpoint-fleet.json` and then only read.

## Other locations

| Location | Holds | Owner |
|---|---|---|
| `~/.config/mlx-workbench/config.json` | Configuration; see [Configuration](configuration.md) | App |
| `<quarantine_dir>/quarantine-ledger.jsonl` | Quarantine and Trash history | App |
| `~/Library/Application Support/mlx-agent/lab` | Experiment database and artifacts | Engine |
| `~/Library/LaunchAgents/ai.cavi.mlxworkbench.endpoint.<slot-id>.plist` | Optional login item, one `RunAtLoad` agent per enabled endpoint. Installing or removing it also removes the earlier `ai.cavi.mlxworkbench.endpoint.plist`. | App |
| `~/.cache/mlx-agent/strata` | Optional Strata runtime | Engine |
| `$XDG_STATE_HOME/mlx-agent/services` (default `~/.local/state/mlx-agent/services`) | Registered serving receipt locations | Engine |

Conversion jobs, their queue, serving processes and training runs leave receipts in the engine's own state; the app reads them and never treats its own records as the authority on what is running.

## Earlier queue files

Before the engine owned the conversion queue, Workbench kept `convert-queue.json` beside its configuration or under `$XDG_STATE_HOME/mlx-workbench` (default `~/.local/state/mlx-workbench`). Those files remain explicit import sources in Activity. Stop the previous queue worker before importing. Import writes the records into the engine queue and preserves the source file and an exact backup.

## Model files

New revision inputs use `<output_dir>/managed/<owner>/<repository>/…/<revision>`; prepared outputs use `<output_dir>/managed-prepared/<owner>/<repository>/recipe-…/<revision>`. Required Hugging Face components use `<output_dir>/managed-dependencies/<update-id>/…`, and HTTP support assets stay in the source revision's `support` folder. The saved review records every location.

The app never moves model files on its own. Conversions write to the output directory. Deletion, quarantine, Trash and source cleanup happen only through their reviewed actions in Library and Disk space.
