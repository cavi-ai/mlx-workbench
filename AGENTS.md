MLX Workbench is the native SwiftUI frontend for MLX Agent on Apple Silicon.
MLX Agent is the backend. Its CLI owns model execution, serving, routing and
serving key generation and validation. Workbench presents state, collects
user choices and sends commands through `WorkbenchAPI`. Keep the CLI usable
independently. The application has no web server.

## Current truth docs

- `README.md` is the entry point; `docs/mlx-workbench/source/pages` is the
  operator guide, published per release to cavi-ai.xyz/docs/mlx-workbench
  (`docs/mlx-workbench/CONSUMER.md`). Behavior changes update the matching
  page in the same change. Feature behavior lives there, not here.
- `Makefile` defines the supported local command surface.
- `mlx_workbench/__init__.py` (`__version__`) is the single version source of
  truth; `CHANGELOG.md` records releases. `make version-bump V=x.y.z` bumps
  both plus the Swift `MARKETING_VERSION` and docs-test constants;
  `tests/test_version_sync.py` enforces the sync.
- Premium feature design specs live in `mlx-mac/docs/premium/`.

## Repository map

- `vendor/mlx-agent` pins the engine. A push to MLX Agent `main` dispatches
  `pin-engine.yml`, which updates the submodule on Workbench `main` directly.
  Check the pinned CLI when changing a command, its output or the operator guide.
- `scripts/mlx-workbench` → `mlx_workbench/__main__.py`: opens the built app
  (`--app`, `$MLX_WORKBENCH_APP`, or the Release build under `.run/swift-build`).
- `mlx_workbench/`: Python configuration utilities used by `make install`/`make check`.
  `config.py` preserves keys it does not manage; `deps.py` reports converter and
  serving dependencies.
- `tests/`: Python unit and release-doc coverage. `tests/fixtures/` is shared
  by the Python and XCTest suites; a fixture change keeps both green
  (`tests/fixtures/README.md`).
- `mlx-mac/`: the native app. The three source folders are synchronized
  groups: a file placed under them joins its target with no project edit.
  Exceptions in the project file keep `Info.plist` and the UI-test
  entitlements out of the build, compile `mlx-macUITests/VisibleTiming.swift`
  in the app target only and add `Services/InlineReasoning.swift` to the
  UI-test target.
  `make test-swift` runs the XCTest suite;
  `make dmg` packages a distribution build (no source path compiled in);
  `DEVELOPER_TEAM=<team id>` and `DEVELOPER_ID_IDENTITY=<certificate SHA-1>`
  sign, notarize and staple it. The app icon
  master is `mlx-mac/assets/app-icon.svg`.
- `.run/`, `.venv/`, `convert-queue.json`: generated runtime state, never a
  source of truth.

## Native app map

Behavior detail for each area is in the operator guide; this lists owners.

- `AppHost` (`@Observable`): shared state and coordinators. Views read only
  the properties they render and observe each child coordinator they display
  with `@ObservedObject`. `AppHost.startLiveServices()` owns all launch-time
  live work.
- Routes: `UI/ContentView.swift`; cross-tab requests go through
  `AppHost.handoffs` (`UI/RouteHandoffs.swift`), one pending request per kind.
- Engine calls: `WorkbenchAPI` (bounded command queues, actor never
  blocked) → `CLIProcess` (argv tokens, own process group, stdout/stderr
  drained on dedicated threads, SIGTERM then SIGKILL after 2 s;
  `CLIProcessRegistry` stops live children on quit). `AgentWorker` isolates
  discovery, status and general reads. `LiveStateClock` shares discovery;
  consumers coalesce updates independently.
  Status calls share a monotonic deadline across startup, queueing and fallback;
  cancellation stops their owned worker, without holding the state lock during I/O.
  Detached work (`convert start`, `serve`) uses its own session and is not stopped.
  `BoundedProcessCapture` runs other commands from blocking workers with an
  output limit and a deadline, including update installation, login-item
  commands and speech-canary preparation. Async callers propagate cancellation.
  `ChildProcess` (`Bridge/ChildProcess.swift`) owns launch, group registration, pipe draining,
  the deadline and stop for `CLIProcess`, `AgentWorker`, `BoundedProcessCapture` and `RuntimeInstaller`.
- Python resolution: `Services/WorkbenchPython.swift` (env → repo `.venv` →
  PATH), shared by every launcher.
- Durable JSON state: `JSONStore` (one lock per file path shared by every
  instance, decoded-value cache keyed by inode/size/mtime, temporary file and
  directory fsync around the replace, symlinks refused). Workflow,
  verification and comparison histories use `RecordArchive` (transactional
  per-record storage)
  through `ModelWorkflowStore`, `VerificationStore` and
  `ComparisonRecordArchive`, on their coordinators' serial I/O queues.
  `ModelDefaultsStore` (`model-defaults.json`) holds per-model serving defaults on a serial queue;
  `ServingSettings.effective` resolves a slot's `overrides` against them; `ModelGenerationDefaults` reads on-disk `generation_config.json` and `config.json` defaults off the main thread.
  Usage and Watch histories also use serial I/O queues. Watch batches new alerts
  in one locked JSON mutation and publishes them after the write succeeds.
- Default state paths: `Services/WorkbenchStatePaths.swift`.
- Model identity and occupancy: `HFRepoID` (cached symlink resolution,
  `HFRepoID.Identity`), `ModelOccupancy` via `AppHost.occupancy`; Stop
  and Unload ask `ServedModelChange` before they run. Reclaim and guidance
  refuse claimed models.
- Library: `LibraryCoordinator` (`AppHost.library`) owns the Library snapshot, its index, scan state and rescans; `loadIfNeeded()`
  shares initial discovery across windows.
  `ModelLibraryBuilder` bounds concurrent output reads. `LibraryProjectionWorker`
  prepares the rows and summary together for `LibraryView`. Inspector tasks
  (`InferenceTaskCoordinator`, `InferenceTaskPanels`, `TaskDestinationPanel`; `ServedTaskSessions` and `ServedTaskAPI` bind served jobs to their original process and engine-owned artifact root); LM Studio source
  (`LMStudioShelfResolver`, `LMStudioShelfPresentation`); Hosted models
  (`ModelHostsCoordinator`, `ModelHostClient`, `HostResourceClient`, one
  `ModelHostAdapter` per provider in `Services/*HostAdapter.swift`,
  `model-hosts.json`, tokens in Keychain).
  `HostHTTPClient` receives bounded data chunks with a per-task redirect fence;
  cancellation and response rejection cancel only that request.
- Inference activity: `InferenceTaskCoordinator` owns one-off task polling by
  engine task ID across routes and recovers active records at app launch.
  `EndpointTestCoordinator` owns transient prompt requests. `ContentView` shows
  their toolbar status and `JobsView` presents details and recovery in Activity.
- Model sources: `ModelSourcesView` combines existing serving inventory and registered
  folders; connection changes reuse `ModelHostEditor` and `ModelHostsCoordinator`.
  Inventory entries remain provider-bound and are never treated as physical duplicates.
- Prepare and intake: `IntakeCoordinator`, `ModelWorkflowCoordinator`,
  `ConversionWorkflow`; Quality Gate: `VerificationCoordinator` with
  per-task canaries in `Models/VerificationModels.swift`; source cleanup:
  `ConvertedSourceCleanup`.
- Run and endpoints: `ServingInspector` (`UI/Views/ServingInspector.swift`) owns the selected endpoint's form sections, captions, and failed-slot recovery actions. `ServeView` composes the section views in `UI/Views/Serve/`; each keeps its state and decisions in its own model. `ServedModelsView` and `MenuBarView` share `EndpointSupervisor` (fleet in `endpoint-fleet.json`,
  JIT gateway, memory policy, source-bound acceleration settings). `EndpointFleetPersistence` owns stamp-cached fleet load and drift-checked save; `EndpointReconciler` owns the timer pass and per-slot start/readback. `SlotDecision` holds the per-slot decision as ordered steps the reconciler applies. `ServeLaunch` decides which runtime,
  Splash preset, and memory policy may be combined. Transient endpoint prompts (`EndpointTestCoordinator`,
  `EndpointTestSheet`, existing bounded `OpenAIEndpointProber`), `FitAdvisor`, `FleetFitAdvisor`, role router
  via `mlx-agent fleet render/apply`, `LaunchAgentManager` (RunAtLoad only).
  `DuplicationPolicyCoordinator` (`Services/DuplicationPolicy.swift`) edits the duplicate-serving allowlist from Settings
  through `mlx-agent serve duplication-policy`: read, preview, second read, confirm.
  For endpoint, router and trained adapter keys, use `WorkbenchAPI.servingKey`.
  It calls `mlx-agent serve key create` or `inspect` and verifies the returned digest.
  Never hardcode a key or fall back to a Swift generator. If the CLI lacks the
  command, surface the failure and keep the current configuration.
  `EndpointSupervisor` reviews changes. `EndpointCredentialStore` keeps confirmed
  credentials in Keychain. Keep raw keys out of argv, logs, fleet settings and exports.
  `ServingMemory` keeps reported model allocations and observed process RSS as separate measurements for Monitor.
  `TailnetSharingCoordinator` (`Services/TailnetSharing.swift`) owns the one Tailscale share through
  `mlx-agent serve tailnet`: preview, hash-confirmed start as an app-owned child with `--watch-parent`, status and stop.
  `TailnetSharingWizard` presents it; Serving, Monitor and the menu bar read its shared address.
  `FrontDoorCoordinator` (`Services/FrontDoor.swift`) owns one `mlx-agent serve front-door` child (`--watch-parent`) on the
  fleet's `frontDoor` port. It passes the verified shared key digest. Selecting a file
  copies the key once and leaves the source untouched. Rotation requires a separate review.
  `WorkbenchAPIRowView` on Serving presents start, stop, copy and setup; `FrontDoorEditor` in Settings holds the port; `ClientSetupSession` offers it to OpenCode as one address for every routed model.
  `QuickConnectSnippets` builds the copyable curl, Python and JavaScript calls shown by `QuickConnectStrip`; protected routes reference `MLX_AGENT_API_KEY`.
- Quick chat: `LocalChatView` and `QuickChatSession` own the temporary exchange in Setup and Use.
  `OnDeviceChat` uses Apple’s system model when available. `LocalChat` checks the selected loopback server.
- Use: `UseWorkspaceCoordinator`, `UseSessionStore` (`RecordArchive` on a serial I/O queue),
  `UseChatClient` and `UseImageStore`; `LocalTextDocument` extracts reviewed text and PDF excerpts.
  `LocalChat` uses `HostHTTPClient` for one unsaved exchange with an explicit loopback endpoint.
  `ReplySchema` defines the strict JSON request and checks completed outputs in both paths.
  `UseWorkspaceView` composes conversation views and the
  existing typed-task panels. `AppHost.handoffs` carries model/server selection. Chat owns
  only its HTTP request; task execution and artifacts remain engine-owned. The app delegate
  waits for the work-session quit save before termination.
- Reviewed inputs: `LocalTextSource` checks selected text before a chat send or retry.
  `TaskRecipe` contains portable inputs. `InferenceTaskCoordinator` rechecks the original
  engine artifacts and `TaskReviewStore` keeps local judgments separate from recipes.
- Media reuse: `MediaReuseCapabilities` reads model-bound engine descriptors;
  `MediaReuseSettings` and `MediaReuseViews` preserve requested settings and present
  reported telemetry. `InferenceTaskCoordinator` owns reviewed adaptive task starts;
  eligibility and execution remain engine-owned.
- Compare: `ComparisonCoordinator` (chat via `ServeProbe`, media via
  `ComparisonMediaRunner`, histories via `ComparisonHistoryWorker`),
  `HostedComparisonCoordinator`; prompt sets via `PromptSetDraft`; classification set
  health and the shared Classify catalog via `ClassificationSets`; outputs in
  `ComparisonOutputStore`. Views: `QuantView.swift`, `ComparePresentation.swift`,
  `CompareMediaViews.swift`, `ComparisonPromptEditorViews.swift`,
  `ComparisonPickerViews.swift`, `CompareSheets.swift`.
  `EndpointSupervisor.confirmRolePromotion` owns reviewed role switches and recovery.
- Client setup: `ClientSetupWizard`, `ClientSetupSession` and `AgentClientAdapters` use the existing wiring transaction for reviewed per-app setup. `CaviConnectionClient` embeds the published CAVI HTTP client in JavaScriptCore and uses `HostHTTPClient` for bounded loopback transport. Regenerate its pinned resource with `python3 scripts/vendor_api_client.py`; Node is needed only for regeneration.
- Wire: `WiringCoordinator` (allowlisted client configs, endpoint-bound inference-key handoffs,
  owner-only writes and backups, content-digest rollback fences and persisted progress for partial rollback retries).
  Client adapters own credential fields; Zed keys stay in its own credential store.
  Config readers return a digest of a saved key, never the key, so the board can flag a key the endpoint no longer accepts.
- Duplicates: `ReclaimAdvisor`, `ReclaimCoordinator`, `Services/Quarantine.swift`.
  `DiskLedger` builds Reclaim's per-model disk table, version groups and suggested removals.
  `ReclaimOwnership` is the protected-path answer; unloaded history refuses a move instead of treating every model root as protected.
  `ModelPurposeStore` owns durable keep reasons; `ModelFamilyReview` builds related-name review groups and identity-bound Compare handoffs.
  `ModelShowdownResults` validates recorded chat cohorts for task-specific result cards and replacement advice.
  Batch moves and quarantine-history refresh use a serial I/O queue; failed
  recovery-record writes restore the moved model or report its recovery path.
- Studies and Training: `LabCoordinator`, `TrainingSession`.
- Terminal: `TerminalSession` runs OpenCode or a shell in SwiftTerm's `LocalProcessTerminalView` through the
  login shell (`-l -i`) with the app's inherited environment; Stop sends SIGHUP. `TerminalWorkspaceView` renders it.
  Launch OpenCode first runs `OpenCodeSetupCheck` (via `WiringCoordinator.openCodeSetup`) and offers `ClientSetupWizard`.
- Watch, notifications, setup and updates: `WatchCoordinator`,
  `AlertNotifier`, `SetupCoordinator`, `UpdateCoordinator` (checkout
  installs), `Services/ReleaseUpdater.swift` (installed builds). Model revision updates use
  `ModelUpdateCoordinator`, `AppHostModelUpdates`, `AppHostModelUpdateSources`
  and `AppHostModelUpdatePreparation`; downloads and conversion completion
  remain engine-owned, and `ManagedModelInstallStore` records source evidence.
  `ManagedModelRecordsCoordinator` publishes those records for Library, Discover, and Scout.
- Diagnostics: `DiagnosticsLog` (`Services/Diagnostics.swift`) records write-path failures to one `Logger` subsystem and keeps the newest 200 for Health's **Copy diagnostics**. Entries hold no keys, prompts or model output.
- Compare file checks run on the ComparisonFiles serial queue. ComparisonMediaIndex
  resolves cells from the current run. WorkflowEvidenceStore serializes imports.
- Workflow evidence: `WorkflowReport` (schema 1) in `workflow-evidence.json`,
  `AgentTaskAdvisor`, `LineageIndexer`.

## Invariants

- Never spawn a process synchronously inside view evaluation; a
  `waitUntilExit` reached from a view body crashes the app. Probes answer
  from prewarmed caches on the main thread.
- Hosted unit tests never start live services or touch real state: live work
  stays behind `AppHost.startLiveServices()`, state paths resolve through
  `WorkbenchStatePaths.hostedTestRoot`, and tests use private `UserDefaults`
  suites. UI tests launch a separate app process.
- The native app never writes `convert-queue.json`; Jobs uses
  `mlx-agent lab queue` (`WorkbenchAPI.conversionQueue`).
- Mutations are previewed, rechecked for drift at confirmation, and move
  files to Quarantine or the macOS Trash; nothing is deleted permanently.
- Hosted inventory refresh is read-only; host memory actions are serialized,
  confirmed, never retried automatically and followed by readback.
- `ComparisonRun.feedsRecommendations` is the only gate into the
  RecommendationEngine, promotion, and showdown: completed chat with ordinary
  serving settings. Recommendations require matching model signatures and
  environment fingerprints.
- Workflow evidence is imported explicitly and never relabeled as current.
- Native serving, verification and chat comparisons default to `--runtime auto`;
  **Start now** and chat comparison lanes select another runtime only explicitly.
  Intake never executes repository code or passes `--trust-remote-code`.
- `make accept-native-gguf RUNTIME_MANIFEST=…` is the only real-data
  acceptance run; never invoke it with an arbitrary local model.
- The app target builds with complete concurrency checking
  (`SWIFT_STRICT_CONCURRENCY = complete`); new code adds no
  `@unchecked Sendable` or `nonisolated(unsafe)`.

## Fast onboarding

- `make install` installs the Python 3.12 environment and converter libs.
- `make start` (also `make run`, `make open`) builds the Release app under
  `.run/swift-build` and opens it.
- `make test` and `python3 -m unittest discover -s tests -t .` run unit tests.
- `make docs-test` and `make docs-verify` run documentation contract checks.

## Ingest/pipeline behavior to respect

- Conversion plans are always previewed first.
- Only one conversion runs at a time.
- Confirmed jobs are written to a durable queue before launch.
- Queue entries are FIFO and auto-drain; they resume on restart.
- Running state is recovered from mlx-agent receipts (queue state is never
  the only authority).
- Queue state defaults to `$XDG_STATE_HOME/mlx-workbench/convert-queue.json`
  with fallback to `~/.local/state/mlx-workbench/convert-queue.json`.

## Security and boundaries

- `config.json` accepts only loopback hosts (`127.0.0.1`, `localhost`,
  `::1`); its key universe is closed (`config._ALLOWED_KEYS`), and Settings
  edits only its visible controls.
- Job arguments are argv tokens (no shell string execution).
- Quarantine is constrained to configured model roots; purge moves files to
  the macOS Trash and never touches the ledger.
- Durable state writes are atomic and refuse symbolic links at the target or
  temporary path (`mlx_workbench/atomicio.py`, `JSONStore`, Swift
  `Quarantine`, `WiringCoordinator`).
- Convert/serve dependencies are pinned in `requirements.txt` and
  `vendor/mlx-agent/requirements-lab.txt`; `make pip-audit` checks them and
  every optional backend lock (`PIP_AUDIT_IGNORES` lists accepted risks).

## Review/build guidance

- Prefer project-local inspection first and keep edits scoped.
- Update this file when execution or integration ownership changes.
- Do not invent cross-repo semantics for conversion or receipt behavior;
  state comes from observed implementation and tests.
