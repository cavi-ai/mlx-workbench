# Changelog

All notable changes to mlx-workbench are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

The single source of truth for the version is `mlx_workbench/__init__.py`
(`__version__`). The Swift app's `MARKETING_VERSION`, the release-docs
contract, and this file's headings are kept in sync by
`make version-bump V=x.y.z`. `mlx-agent` is vendored under `vendor/mlx-agent`
and is versioned independently; its pin follows mlx-agent `main`.

## [Unreleased]

### Added

- Quick Connect offers a JavaScript `fetch` snippet for chat routes.
- Health has **Copy diagnostics**: the newest 200 write failures the app recorded since it started.
- The wiring board, Check existing setup and Launch OpenCode flag a client whose saved API key the endpoint no longer accepts.
- **Settings → Updates** checks a not-ready release once more after 15 minutes and sends a notification when it can be installed.
- Use offers source separation and image segmentation tasks; the music form adds cover, repaint and added-track modes with musical structure and ACE-Step tuning.

### Changed

- EndpointSupervisor keeps the serving interface while fleet persistence and slot reconcile live in EndpointFleetPersistence and EndpointReconciler.
- AppHost keeps startLiveServices as the launch entry while managed-model record publication lives in ManagedModelRecordsCoordinator.
- ServingInspector owns failed-slot recovery actions; ServeView keeps route selection.
- Use keeps work sessions in a resizable **Sessions** rail and **Request settings** beside the conversation instead of a sheet.
- Serving endpoint details show labelled fields with **Technical details** instead of raw key/value and JSON dumps.
- Native UI tests clone one shared prepared Tart VM, `workbench`, from Tart's shared storage in every checkout instead of a per-checkout VM store.

### Removed

- Serving no longer imports `endpoint-config.json` or the `roleDefaults` field of `endpoint-fleet.json`.
- Histories no longer import `model-workflows.json`, `verification-reports.json`, `comparison-runs.json` or `hosted-comparison-runs.json`; fleet files accept only current role names.
- The older single login-item plist, the older OpenCode `provider` entry and conversion queue files older than schema 1.2 are no longer read.
- Workbench no longer falls back for engines without service discovery, scoped checks, update preparation, storage admission or the active task list.
- Prepare no longer offers fixed 4 and 8-bit choices when a source reports no supported formats.
- The unused Python bridge, quarantine, serve-preset, GGUF preflight, audit and queue modules, their tests, and `make test-live-scan` (use `make test-swift-live-scan`).

### Fixed

- Windows keep the selected appearance through full-screen transitions.
- **Settings → Updates** shows a release without its disk image, or a nightly that is being replaced, as not ready with a prompt to check again instead of **Update failed**.
- Disk space shows how many quarantine history entries could not be read, or why the whole history was not read, above the quarantine list.
- The Workbench API row on Serving shows an error with the file path when the key file local clients read cannot be written; the Workbench API keeps running.
- Serving can set aside an `endpoint-fleet.json` that cannot be read and start with no endpoints; the original file is kept beside the new one.
- Activity queue import now describes the engine conversion queue. The unused Web Queue view is gone, Compare inspection reads cached file checks, and Serve recovery no longer probes the log path while building the view.

## [0.18.0] - 2026-12-17
### Added

- Saved endpoints now support explicit **Runtime** selection (`Automatic`, `Splash`, `MLX-LM`, `MLX-VLM`, `Strata`), unblocking **Splash presets…** for Splash endpoints while keeping **Text · Strata** available in **Start now**.
- Degraded Serving and Monitor banners add a one-click **Switch to Splash & restart** recovery action when the automatic backend lacks support for a model architecture.
- Custom numeric token entry and presets up to `1,048,576` tokens for Serving max response tokens, Monitor headroom context, and Compare pickers.
- Model verification now records cold-load time, median latency/duration, and verified runtime on `VerificationReport`, displaying them in Library Inspector’s **Measured** section.
- Library and Monitor Inspector show a separate copyable/Finder-revealable **Model files** row beneath the portable **Model ID** (`org/model`).
- **Fleet router…** highlights the currently selected endpoint's status, separates `fleet-router.yaml` routes from direct loopback audio/media routes and skipped endpoints, and shows Copy/Reveal controls for the target file.

### Changed

- **Use** workspace uses resizable `HSplitView` panes, a collapsible sidebar toggle, a compact mode badge, clean destination status labels without raw ISO-8601 timestamps, and a responsive wide two-column task layout.
- Serving Inspector balances body sections across two columns at ≥ 960 pt (`Load` + `Server` opposite `Inference`), keeping inference controls and save actions reachable without scrolling.
- Review model update auto-populates the selected installation from Library/Inspector rows and shows an **Already up to date** confirmation card with **Done** when local files match the latest revision.
- Inline error and status banners parse `BridgeError` headlines, remediation steps, optional dismiss/action controls, and copy/Finder-reveal file path chips.

### Fixed

- Endpoint supervisor preserves explicit user action errors across periodic healthy reconcile ticks and filters out trained-adapter endpoints during base-model update checks.
- Verification `keepAnyway` routes persistence errors per model and drains queued verifications, while update verification cancels cleanly via canonical path matching.
- Hugging Face doctor cache inspection resolves symlinks and honors explicit finding paths; intake incomplete cleanup checks that targets live inside `managed/`.
- Column customization sync in Library uses an async generation guard so narrow layout transitions no longer overwrite user-selected columns, and revealing a model clears hidden sidebar filters.

## [0.17.0] - 2026-12-15
### Added

- **Quick chat** in Setup and Use can answer a first question without Python or a server when Apple’s on-device model is ready on macOS 26 or later. You can also connect to an existing local server. Each destination keeps its own draft until you close Quick chat.
- In **Use**, review and attach selected lines from a text file, Markdown file or PDF with selectable text. Workbench rechecks the source and destination before sending.
- Request a JSON object with required fields from a compatible server, or check a saved reply locally without sending another request.
- **Compare** can check completed chat and classification runs against an earlier baseline and copy a redacted JSON report.
- Save reviews of classification and music outputs and reuse their inputs in a new task draft.

### Changed

- macOS folder prompts explain why Workbench needs access to selected model folders and external drives. The app includes a privacy manifest for file metadata, disk space, elapsed time and preferences.
- Setup checks which tools you can reuse, confirms your saved model folders and suggests a next step after scanning. Client setup shows which configuration, connection and tool checks passed.
- Library keeps the last scan visible during refresh and marks unchecked models. Switching directly between Library and Serving preserves your search and filters.
- Serving separates discovered servers from saved endpoints. Search ready models by name or path and reopen the picker at your selection.
- Saved comparisons load results as needed. File checks run in the background, and Compare rechecks saved history before importing a workflow report.
- MLX Agent reuses inventory checks during model discovery. Workbench closes idle engine processes after 90 seconds. Running scans, conversions and model servers continue uninterrupted.

### Fixed

- Completed MLX-LM replies hide the paired control markers that can appear when reasoning is off.
- Monitor and the sidebar stay within the window. Full-screen toolbar controls remain readable, and the memory popover fits its contents.
- The model picker keeps the first keystroke when it opens. Serving preserves exact model paths when matching endpoints.
- Serving now lists Qwen3-VL as the model family that supports image feature reuse.

### Security

- Developer ID builds now sign and notarize the disk image as well as the app inside it. Release checks verify both before distribution.
- MLX Agent now creates serving keys for Workbench. During first setup, you can also select an existing private key file for the engine to verify. Previously saved keys continue to work.

## [0.16.0] - 2026-12-11
### Changed

- Library, Serving, Compare and Activity lead navigation.
- Compare reviews and confirms a switch for a specific chat role before saving its preference.
- Library search and recommendations run off the UI thread; overlapping rescans coalesce.
- Stable release uploads require candidate-bound pinned-engine and real-model acceptance evidence.

### Fixed

- Removed unused `orjson` from the optional ACE-Step backend lock.
- An incomplete discovery cannot restart an endpoint from an affected receipt location. Serving, Monitor and the menu bar share one observation.
- Probe cleanup verifies process identity, including when a port has been reused.
- Login startup uses inherited model defaults. Monitor distinguishes saved and reported settings.
- Same-size model file edits invalidate prior evidence on rescan.

## [0.15.0] - 2026-12-10
### Added

- Use adds a one-click **Start & Chat** inline flow for verified saved endpoints that fit in memory, falling back to confirmation when role choice, verification, or memory holds require review.
- Serving supports inline **Save & restart** editing for running endpoint inference settings, API key authentication, and ports with occupancy, idle-request, and destination-port checks.

### Changed

- Standardized user-facing route and action terminology across the app and operator guide (**Serving**, **Convert**, **Disk space**, **Convert to MLX**, **Open Serving**, **Use in Serving**), kept the session history column visible on wide Use windows, and omitted the unconfigured Catalog metadata panel on Discover.
- Replaced root `@ObservedObject` invalidations in `ContentView`, moved `RecordArchive` to persistent SQLite WAL with summary projection, isolated `UseWorkspace` composer and streaming state (30 Hz UI throttle and debounced saves), replaced `ServingInspector`'s double-pass `ViewThatFits` form wrapper with a viewport width check, split `AgentWorker` status and general lanes, batched model library builds, indexed verification reports, cached quarantine ledger reads, and gated inactive `TimelineView` animations.
- Eliminated Serving page 3-second polling and layout lag by keeping steady-state `EndpointSupervisor` background reconcile and unchanged `ModelWorkflowCoordinator` server polls free of spurious publications, isolating `ServingInventoryCoordinator` RSS memory updates from its `@Observable` structural state, removing root `@ObservedObject` / `GeometryReader` / nested `ViewThatFits` / `.id(...)` resets in `ServeView` via localized leaf subviews and a cached model index, and lazily mounting collapsed Serving disclosure sections.
- Pruned dead UI/model code (`RunRunwayView`, `WorkspaceModels`) and deduplicated `project.pbxproj` test build entries, while documenting Forgejo development setup.
- Library groups the selected model’s readiness, runtime or backend, and next action. Serving keeps endpoint state visible beside connection controls at smaller widths and groups advanced settings below. Compare gives recorded replies the primary reading area.
- Use gives new conversations a centered message field and puts server setup beside the draft when a connection is needed. In the transcript, your prompts are distinct from model replies.
- Activity puts the latest finished inference above its history and lets you open verified results directly. Study and Training status warnings appear when there are known jobs to check.

### Fixed

- Hardened Python `>= 3.11` and bundled runtime/GGUF root discovery, switched `RuntimeInstaller` output draining to non-blocking POSIX `read()`, and hardened `CLIProcess` / `AgentWorker` non-zero exit handling, noisy stdout JSON envelope extraction, and allowlisted child environments.
- Fixed `UseChatClient` local repo/symlinked-receipt/eager-server matching, `EndpointCredentialStore` Keychain duplicate-update handling and ACL recovery messaging, Splash serving profile runtime propagation, `Config` agent-path synchronization, `ModelWorkflowCoordinator` output overrides, `ClientSetupSession` Front Door gating, and awaitable staggered startup in `AppHost.startLiveServices()`.
- Serving clears previous execution-wait and release-after-request settings when they are turned off. Workbench API setup offers chat-capable routes, and classification endpoints get a System One connection example.
- One-off runs check the engine’s task records independently of the window’s rendering, so short jobs can settle even when live status updates are delayed.
- Compare identifies interrupted runs that need cleanup, restores their saved models and prompts, and checks ownership before stopping the original server.

## [0.14.0] - 2026-12-04
### Added

- Activity shows one-off inference and endpoint prompt runs across the app. Open it from the toolbar for elapsed time, step progress and estimated time remaining when reported, and token counts and throughput for prompts when available.
- Serving offers **Remove Server…** from the selected endpoint and its contextual menu. Removal stops the managed server and keeps its model files.

### Changed

- Serving uses side-by-side sections in wide windows and stacks them on narrow ones. Discovered servers show reported launch settings and open client setup with the selected endpoint filled in.
- Library filters and groups the model catalog with less repeated work.

### Fixed

- One-off submissions guard against duplicate starts and reconcile delayed and terminal records from task history.
- Prompt cancellation closes its request. Saved server removal can be retried after an interrupted stop.

## [0.13.0] - 2026-11-26
### Added

- Serving: the endpoint list opens with **Roles**, one row per serving role on its canonical port. **Choose model…** assigns a role, **Change model…** swaps its model on the same port, **Add custom endpoint…** serves a model on a port you pick, and **Model router…** routes follow each endpoint's role. Up to sixteen endpoints can be saved.
- Serving: **Serving defaults** store inference settings, memory policy, load on request and Splash preset per model. Endpoints follow them for every field they do not set themselves; the inspector marks each field **Model default** or **This endpoint**, and a changed default previews the endpoints it restarts before saving.
- Serving: **Presets** lists the chosen preset's settings that differ from the model default with their source, and **Show JSON…** copies it without any key.
- Serving: **Serving Doctor** opens from Serving, the menu bar and blocked removals, and stopped Strata endpoints offer a serving profile review.
- Monitor: **Memory** splits physical memory into Activity Monitor's categories and lists the processes using the most; each endpoint has Performance, Settings, Memory, Connection and Source cards, with wait, prompt and decode shares of the last response.
- Settings: **Appearance → Theme** offers System, Midnight, Graphite and Paper.
- Library: search matches each model's type, sidebar category and use cases, and Model sources show each model's type as a colored icon and tag.
- Library: projectors and drafters with no conversion of their own are **Companion**, with **Convert base model…** when the base GGUF is beside them or **Get base model…** for their repository. A projector attached to a converted model is **Ready** with **Open converted model**.

### Changed

- Engine: `mlx-agent` advances from 0.16.0 to 0.17.0 with image segmentation, stem separation, word timestamps, reference-image renders, project Splash caches, stage timing and scan status for attached projectors and port-less drafters.
- Serving: the front door is the **Workbench API** row at the top of Serving, on **Settings → Serving → Workbench API port** (default 8090). Protected endpoints and the Workbench API share one Workbench key in Keychain, and Quick Connect switches between **Direct** and **Workbench API** snippets.
- Serving: a selected endpoint is one scrolling form under a pinned bar with its state, base URL, port, key lock and **Start server…**.
- Removal no longer pauses for engine-owned gateways whose model list needs an API key, or for saved hosts with no server.

## [0.12.0] - 2026-11-23
### Added

- Serving: **Settings → Serving → Front door** runs `mlx-agent serve front-door` on one loopback port with a shared Keychain key; **Use front door key…** adds a stopped endpoint, and **Connect app…** wires OpenCode to the front door with every routed model. The front door also routes typed `/v1/embeddings` and `/v1/systemone` endpoints, refreshes its routes when an endpoint starts, stops, swaps or is removed, and answers `409 ambiguous_model` for a model name two endpoints advertise.
- Serving: **Quick Connect** on each running endpoint in Serving and Clients copies curl (Chat Completions, Responses, Messages, Embeddings) and Python (OpenAI, Anthropic) snippets for the endpoint or the front door; protected snippets read `MLX_AGENT_API_KEY` and never contain a key.
- Serving: **Serving defaults** assign Coding and Utility roles to load-on-request endpoints. OpenCode setup uses the Coding endpoint, Utility can release weights after each request, including with a Splash preset, and the menu bar lists each role's endpoint.
- Serving: up to eight saved endpoints, with a **Fleet co-residency budget** bar that combines per-modality estimates, dormant load-on-request endpoints, Splash memory caps and the shared agent memory limit. Keyed MLX-LM load-on-request endpoints take a 16–2048 MiB shared prefix cache, load-on-request endpoints an execution wait of 0–3600 seconds, and Splash endpoints show the effective context beside the configured limit.
- Clients: **Test connection** for OpenCode, OpenClaw and Hermes also checks that the model returns a tool call, within 10 seconds, and reports it apart from the text result without running the tool.
- Library: **Classify** opens on the first built-in test set entry, ready to start; **Test set** lists built-in sets, then classification sets saved in Compare, then **Custom**, and **Score on this set** opens Compare with the model and set selected. Validation messages appear after an edit or a start attempt, and choice options take descriptions.
- Compare: classification prompt sets show scored questions, options never expected, and each model's latest accuracy on the set.
- Compare: imported ComfyUI image workflows can use local Flux, SD3, UNET, dual and triple CLIP, custom sampler, model-only LoRA and ControlNet nodes.
- Prepare: linked outputs and related ready models in Library show before conversion, with **Open in Library**.
- Monitor: a system headroom panel shows available and total memory.

### Changed

- Engine: `mlx-agent` advances from 0.14.0 to 0.16.0 (`fca9bce`) with OpenClaw wiring, Ollama cloud models excluded from the local scan, Splash effective context reporting and project-scoped caches, bounded JIT gateway and front door waits, front door routes refreshed before answering, conversion queues scoped to the selected receipts folder, and an `image_segmentation` task that writes a PNG mask from a local SAM 2 checkpoint, with a 512 MB task controller memory margin.
- Activity: a toolbar control shows live conversion, queue, verification and comparison states and opens Activity from any workspace; in-flight work and recent conversions come first, with job diagnostics in **Details**.
- Library: models are grouped by family by default, **View options → View as table** shows sortable columns, and details sit beside the list on wide windows or open in a sheet on narrow ones.
- Use: wide conversations keep model and connection controls beside the transcript.
- Model sources: Ollama tags with the same digest appear once with every connection in the details, and Ollama models that run remotely show as Cloud and stay out of local Sources, memory and unload actions.
- Clients: OpenClaw setup writes `${MLX_AGENT_API_KEY}` instead of the endpoint key, updates an existing `mlx-agent` provider in place and lists every model the endpoint serves.
- Serving: the **Agent sessions** Splash preset starts with reasoning effort none and a thinking budget of 0.
- Serving: the native macOS menu bar item can be shown again from Settings.
- Serving: the login item starts every enabled endpoint at login, one `RunAtLoad` agent each, and refuses a won't-fit fleet until **Install anyway**.
- Training: a reviewed adapter can be saved as an unverified MLX-LM endpoint without inheriting the base model's verdict; when the engine supports it, the endpoint can load on request and require an API key.

### Fixed

- Activity: conversion status stays current across workspaces and after the previous polling limit. Unreadable status keeps the last known state visible.
- Engine calls: a command writing more than the 8 MiB capture limit finishes instead of stalling on a full pipe, and a status worker that fails to start retries after a cooldown.
- Reclaim: a local server that has stopped listening drops out of removal checks after successful discovery; removal waits for comparison history and model purposes to load, and a removal error names the source that could not be checked.
- Serving: explicit starts wait only for the requested endpoint, failed login-item installs roll back, and background discovery polls less often while idle. **Start now**, saved endpoints and the login item refuse Splash, profile, acceleration and memory-policy combinations that cannot run together.
- Use: long inline reasoning streams are parsed incrementally and displayed in batches.
- Use: the message field is a canvas field with a hairline, and the token limit stays in **Request settings**. **Start server…** reviews a loopback server in the chat; **More settings…** opens Serving. The toolbar says a model failed to load. Sidebar labels are **To convert**, **Disk space**, **Convert** and **Experiments**. Serving names sources that missed the latest refresh.
- Library: **Classify** sends choice criteria as labels with descriptions, which Kev models require.
- Library: the inspector fits its 320 pt minimum column without clipping; a task model's panel sits under its actions, music settings wrap, and the empty-caption hint is muted until typing starts.
- Settings: `config.json` numbers 0 and 1, such as `fit_reserve_gb: 1`, read as numbers, and booleans in numeric fields are refused.
- Terminal: **Launch OpenCode** checks OpenCode's merged global config for a Workbench provider served by a running chat server; otherwise it shows **OpenCode has no Workbench models.** with **Set up OpenCode** (or **Open Run** when nothing is serving) and **Launch anyway**. OpenCode wiring keeps the models already listed for the same port.
- Compatibility tools: Quarantine purge passes paths with quotes or backslashes to Finder intact and reports a Finder timeout, GGUF architecture detection reads past large tokenizer arrays, and `serve-presets.json` loading skips malformed or duplicate presets.

## [0.11.0] - 2026-11-18
### Added

- Settings: **Duplicate serving** under Serving lists the models allowed on more than one endpoint, and **Allow a model…** or **Remove…** changes the list after a review of the exact models.
- Serving: **Save as endpoint** selects or creates a named Splash preset for a load-on-request endpoint, and a running Splash endpoint reviews a replacement preset and applies it when idle. Presets set memory and context limits, draft-row verification, reasoning effort, thinking budget, KV and cached-state precision, the persistent SSD cache and its quota, and residency, grouped by Decoding, Cache, Limits and Residency, with **Balanced**, **Agent sessions**, **Repeatable output** and **Quick answers** starting points.
- Serving: **Share via Tailscale…** shares one running chat endpoint that requires an API key with the devices your tailnet allows, over HTTPS, after you review its address and model ID; the Tailscale address shows in Serving, Live Monitor and the menu bar, which also offers **Stop sharing**, and sharing ends when Workbench quits.

### Changed

- Engine: `mlx-agent` advances to 0.14.0 with Splash 1.7.0 tuning, Tailscale sharing, one endpoint per model with a duplication allowlist, serving workflow stages and handoffs, shared instruction prefixes and the LTX-2.3 video backend; Splash requires 1.7.0 or later.

### Fixed

- Navigation: ⌘1 through ⌘9 follow the sidebar order, and a collapsed sidebar group shows its pages' counts, so Watch alerts stay visible while System is collapsed.
- Serving: a start refused because the model already has an endpoint names that endpoint's address, runtime, state and whether it requires an API key.
- Library: video and 3D tasks recorded with conditioning inputs open in Recent tasks with their results and list those inputs.

## [0.10.0] - 2026-11-16
### Added

- Library: a **Type** column names each model's kind (Text, Vision, Image, Video, Music, Voice and others), and the inspector's **Inference** section lists Splash, Strata and other options with experimental ones marked; **Serve with Splash** opens Start now with Splash selected, Splash appears in the inspector and Compare lanes only for models whose family the scan reports Splash serves, and vision projector GGUF files show as **Projector** with their base model.
- Monitor: provider-reported model allocation, model process RAM, gateway RAM and shared host RAM show separately, each observed process counts once, and the selected endpoint's memory owners and address show beside the table.
- Prepare: **Output precision** offers FP16 or FP32 and 2, 3, 4, 5, 6 or 8-bit quantization where the model's converter supports them, each precision previews to its own output folder, and **Default bits** adds 2, 3, 16 and 32.
- Reclaim: **Models** counts disk under the scan folders once per file, lists unrecognized space by folder, and groups versions of one model across MLX, GGUF, the Hugging Face cache and Ollama in a sortable table with exact space freed and removal of any other version, Ollama tags included; fine-tunes stay separate models, a version is kept only when serving, preferred or marked **Keep**, **Suggested removals** names identical copies and other versions to remove and why, **Compare model files** matches standalone model files by full SHA-256 and moves the copy you do not keep to Quarantine with **Put back**, **Copy model review JSON** exports inventory, protections and assessed comparison evidence, and **This Mac** shows memory, disk, processor load, swap and each loaded model's MLX cache with a reviewed **Release cache…**; Model sources columns sort.
- Terminal: a Workspaces page launches OpenCode or a shell in a chosen folder through your login shell, inside the app, and links to OpenCode's installation guide when the shell cannot find it.

### Changed

- Engine: `mlx-agent` advances to 0.13.0 with an authenticated front door for local routes, Splash serving, typed task endpoints with OpenAI embeddings, one memory budget across endpoints and agent processes, serving workflows, and FP16, FP32 and 2- to 8-bit conversion.

### Fixed

- Compare: lane tiles keep one size, a lane blocked for the whole run says so once, and a chat comparison with no recorded output groups models by reported error with **Details** while a mixed run keeps its available outputs.
- Connect app: setup follows symbolic links in a client's config path and writes the real file, and **Choose Folder…** sets the folder that holds the config.
- Serving: a model whose load failed leads the toolbar label with a **needs attention** badge and the label shortens to fit the toolbar instead of overflowing, and its **Needs attention** status in Serving and Monitor opens the engine's reason in place; the toolbar counts the models Monitor lists, the endpoint list separates live endpoints from saved configurations and links endpoints serving the same local model path, and **Start now** checks discovered running servers before preview and launch and offers **Open existing endpoint**.
- Watch: Overview shows the last successful model update check with **Check now**, and a failed check keeps existing alerts and retries after an hour while Watch is on.

## [0.9.0] - 2026-11-12
### Added

- Serving and Compare: Splash runs from **Start now** and per chat lane, so one model compares across MLX-LM or Strata and Splash side by side; the guide adds a Splash page.
- Clients: guided setup for OpenCode, OpenClaw, Hermes, Codex and Claude Code with endpoint-bound credentials, backups, **Test connection** over Chat Completions, Responses or Messages, and **Undo setup**.
- Monitor: live serving status, reported token usage and response throughput for active endpoints.
- Serving: **Model sources** for provider inventories, connections and registered folders, and reviewed opt-in video and mesh reuse with cache budgets.
- Serving: music models generate sound effects and ambience. **Settings → Serving** applies a shared agent memory limit.

### Changed

- Run: one serving surface. Served models, API keys and other local services moved from the Served models window into Run; the toolbar and menu bar open Run.
- Window: follows the system appearance, uses the system sidebar and opens on Library; the sidebar filters models by kind with counts, lists sources and models needing conversion, and pages drop the repeated in-content heading.
- Run: unanswered inventory sources fold into one line and service details fold under Details.
- Library: one row per model with Name, Size, Fits and State (including Serving), a search field that takes a Hugging Face link with **Add**, grouping and filters under **View options**, and an inspector led by **Chat**, **Serve** and **Compare** with Memory and Measured summaries; lineage details and raw model evidence show as labeled rows.
- Toolbar: names serving models alongside loaded ones when some served models are not in memory.

## [0.8.0] - 2026-11-07
### Added

- Serving: a shared inventory shows discovered engine and local provider services, reported model locations, residency and observed memory, with reviewed Stop and Unload controls.
- Menu bar: observed models, serving controls, Settings and the main window remain accessible after closing the last window.
- Watch: model updates review pinned revisions, GGUF bundles and vision projectors, prepare conversions, verify replacement Strata profiles, resume interrupted work and offer recoverable cleanup of previous or failed files.
- Run: memory policy review covers idle unloading, reserves, pressure handling and supported Strata budgets. Vision endpoints can opt into reuse of image features.
- Quality Gate: a text LLM that passes verification gets an agent-readiness check, a tool-call round trip over Chat Completions, Anthropic Messages and OpenAI Responses plus a 16,384-token prompt, shown in Prepare and the Library inspector without changing the verdict.
- Compare: **Classification** grades classification models such as Laya against expected answers to choice, score and true-or-false questions, and **Hosted & mixed** runs them beside System One servers such as Kev, added in Library as **System One** hosts; the Library inspector lists each classification model's recorded results beside the other lanes'.
- Prepare: 5- and 6-bit conversions where the model's converter supports them, including Laya at 6 bits, and **Settings → Default bits** offers 4, 5, 6 and 8.

### Changed

- Engine: `mlx-agent` advances to 0.12.0 with cross-folder service discovery, pinned source downloads, conversion completion checks and Anthropic Messages and OpenAI Responses support in JIT gateways. Python 3.11 or later is required.
- Storage: new downloads and prepared updates use managed model folders; existing provider caches stay in place. Scans use selected locations and the managed output folder, with no automatic expansion from empty root lists.
- Compare: **3D generation** accepts resolution 512, 1024 and 1536; new entries and the built-in **3D shape** set leave resolution and steps empty, so each model runs at its own defaults; the mesh preview frames the whole mesh, stops zooming in at its bounds without clipping the surface, and opens full screen from its corner button.
- Discover: **Browse candidates** opens on the most downloaded MLX models, four per role in one list in Hugging Face order, offers **Trending**, **Newest** and **Search Hugging Face**, leaves out GGUF-only repositories, marks the first tool-calling chat model that fits this Mac **Recommended for this Mac**, and inspects only the repositories it shows.
- Library: weights that need converting offer **Convert to MLX…** instead of **Prepare to run**, and vision projector files and drafters no port converts offer no conversion.

### Fixed

- Builds: distribution archives use the imported Developer ID certificate instead of requesting a development certificate.
- Settings: engine detection recognizes the configured checkout and preserves its path when another engine cannot be found.
- Health: Doctor checks explicit client files, receipts and selected cache locations instead of walking the app's working directory.

## [0.7.1] - 2026-10-22
### Fixed

- Docs: the overview's and Compare guide's Library task links open the Local inference tasks section.

## [0.7.0] - 2026-10-22
### Added

- Clients: a setup doctor in Clients and Health shows config diagnostics and installation guides, creates or repairs one client config through the existing preview, backup and rollback flow, and adds local host connections through the shared connection editor.
- Run: Try a prompt sends one test question to a running endpoint and its adapter, with cancellation, separate reasoning and Configure clients after an answer; tests never mark a model verified or enter comparison history.

### Changed

- App: Library scans and refreshes, runtime checks and saved histories load and save off the UI thread with the previous inventory kept visible, serving status checks reuse one running engine process, and screens redraw only when the state they show changes.
- App: workflow, verification and comparison histories are stored per record with the original JSON kept as a backup, and comparison outputs load when a run is selected.
- Builds: signed disk images must pass installation and bundled-runtime source preparation checks before upload and keep their acceptance receipts; an unpublished candidate can be built from an explicit commit.
- Engine: vendored mlx-agent advances from 0.9.0 to 0.10.0: credential redaction covers more commands and token formats, the coding probe runs in an isolated interpreter, capture volumes tolerate other disk images attaching, the CLI starts in less than half the time, inference timeouts report `<verb>_timeout`, discovery inspects six models at a time, installs journal each file, newer provider CLIs get a `provider_untested` warning instead of being unsupported, the mlx-audio lock carries Kokoro's speech dependencies, and backend locks pin opentelemetry-api 1.45.1.
- Library: new image tasks start at 1024 × 1024, 40 steps and seed 42 with optional Advanced settings, and a task the selected engine cannot run keeps its inputs and links to Health.

### Fixed

- App: saved state files are flushed to disk when written, and concurrent saves to one file or history archive no longer drop updates.
- App: update installation, login-item commands and speech-canary preparation have bounded process lifetimes, the login item starts only the reviewed serving plan, and cancelling speech preparation stops its process.
- Builds: CI imports a Developer ID Application identity into a temporary keychain before signing fresh disk images.
- Clients: rollback preserves configs edited after wiring and allows retrying partial failures without repeating successful restores.
- Compare: local chat comparisons check servers through the lightweight health endpoint and keep the selected model path, so a cached model can no longer replace a lane.
- Compare: the chat results matrix shares the window width with wider model and prompt columns, shrinks after the window is resized and scrolls horizontally for large prompt sets.
- Compare: reasoning tags split across streamed chunks stay apart from the answer, and cancelling an output load shows no error.
- Library: scan retries clear the previous error, and scan timeouts give Library-specific guidance.
- Reclaim: GGUF quarantine restores the original file when its recovery record cannot be saved, and batch moves run in the background with progress.
- Run: failed endpoint stops remain visible and can be retried after disabling or removing the endpoint, and endpoint settings are saved before changes apply.
- Settings: Detect shows its progress and result, keeps the current engine path when it finds nothing or fails, and recognizes verified copies of the prepared bundled runtime.
- Updates: a Beta checkout update installs the exact commit it offered, and changing the channel discards older offers.
- Watch: new alerts arrive together and alert storage errors are shown.

## [0.6.0] - 2026-10-21
### Added

- Activity: running comparisons show their progress and pending cleanup, with Cancel comparison and Retry cleanup.
- Compare: chat lanes can run one Strata model with separate speculation, expert-memory and context settings, and Find best settings prepares a four-lane search that suggests the fastest eligible first-answer or completed-response configuration once every lane is reviewed.
- Compare: chat lanes record sampled system headroom, answer latency, finish reasons, token use, server-reported cached prompt tokens and speculative draft counts, with a memory and answer-latency chart and paired speculation on/off summaries.
- Compare: a running comparison can be cancelled with its recorded samples kept, and a chat server left behind by a restart needs explicit cleanup before the next run.
- Compare: Hosted & mixed comparisons run hosted and local chat models together and ComfyUI image workflows, recording each lane's identity, outputs and conditions (system headroom, host activity, loaded models, device memory) and rechecking each hosted model before its lane.
- Compare: chat results show a model-by-prompt outcome matrix beside an answer reader with formatted code, collapsed reasoning and full-output A/B.
- Discover: task recommendations sit beside candidate browsing, and Stop discovery keeps the previous results with their search settings.
- Docs: the hosted operator guide covers every screen, Strata, configuration, state files, make targets, troubleshooting, development and security.
- Health: optional backends show their installed state, target version and tasks, and a model missing its backend opens a reviewed install from Library that returns to the model after a fresh scan.
- Library: classification, music, transcription, speech synthesis, image generation and understanding, and video understanding and generation run as inspector tasks with history, retained inputs, reuse, cancellation, playback and verified export.
- Library: the Hosted models source connects to Ollama, LM Studio, ComfyUI, llama.cpp and OpenAI-compatible servers on loopback, with Keychain tokens, Test connection, dated inventory, Ollama model details and running models, and ComfyUI device memory.
- Library: hosted models can unload one Ollama model or LM Studio instance, or free ComfyUI memory, after a reviewed activity check, with the inventory read back afterwards.
- Library: Compare opens supported chat and media comparisons with the selected model in lane A.
- Library: an empty library offers Add from Hugging Face, Settings and rescan, and empty search or filter results offer clearing them.
- Memory panel: saved hosts show their loaded models, memory and activity, and Run and the panel inspect process memory by name, PID and resident RAM.
- Overview: progress shows task-specific stages, and the next action follows each model's runtime.
- Run: completed Strata comparison lanes save as named serving profiles verified by the canary suite, which can be renamed, removed, copied with new settings, compared, and reviewed with their evidence and memory before loading.
- Setup Assistant: distribution builds prepare the bundled engine runtime, and setup checks prerequisites with copyable commands, reports actual readiness, and installs with cancel and retry.
- Strata: the optional Strata runtime installs on request and prepares local GGUF profiles for Run and chat Compare.
- Studies: Studies sits in the Lab sidebar, explains recipe capture blockers and video study settings, and asks before discarding edited experiment drafts.
- Training: Use in Run serves a completed LoRA adapter on its recorded base, Check setup reports runtime, cached base and dataset split problems with repair actions, and a chat dataset editor writes training and validation JSONL whose problems link to the affected example.

### Changed

- Activity: current study and training work and failed conversions come first, settled jobs collapse, and failed status reads and training jobs offer retry, Health, log and setup actions.
- Add from Hugging Face: a repository already in the cache says so instead of a download size, and Prepare's quantization tiles estimate fit from its task.
- App: graphite surfaces, yellow actions, consistent headings and a new icon, with the Library inspector as a sheet in compact windows.
- Clients: Refresh detects added and removed clients, and the empty board shows the supported writable clients with setup guidance.
- Compare: inline `<think>` reasoning is kept apart from the answer, Fastest goes only to lanes that answered every prompt, decode speed is withheld when streamed tokens arrive in one burst, and music prompt sets use the same editor, reuse sheet and save rules as every other mode.
- Engine: vendored mlx-agent advances from `fe315aa` to 0.9.0, adding durable inference tasks, optional Strata serving, LoRA adapter serving and setup checks, `serve start --thinking off`, backend readiness and duplicate-folder and Ollama store groups in scans, and cached intake sources; training previews refuse splits smaller than one batch and unsupported base architectures and use the selected Hugging Face cache.
- Health: Python, conversion and serving checks are labeled as base-environment checks, with optional backends and Strata explained separately.
- Library: the Status column shows Verified, Failed checks, Verifying… or Ready for ready models, Modified shows each MLX model's newest file time, and models whose backend is not installed show Needs Runtime and stay out of Compare.
- Library: the Source picker lists All models, LM Studio and every saved host, keeping the table's state and the selected host, model and instance.
- Library: fit estimates sit under a neutral Memory fit heading.
- Prepare: moving the original source to the Trash is offered, and runs after verification, only when the source is inside the model folders in Settings.
- Reclaim: scans show their coverage, duplicate MLX model folders and Ollama store models appear in Duplicate groups (identical copies as reclaimable duplicates, other bit widths of one model as informational groups), and folder copies open a preview before review.
- Run: ready Library models open a serving preview without a conversion record, using each model's own runtime.
- Settings: Run's endpoints replace the Workbench API host and port fields, and catalog refresh is disabled when no provider is configured.
- Training: batch size is editable, each preview chooses a fresh adapter output folder, and unavailable base selections stay editable.
- Verification: canaries serve with reasoning switched off where the chat template allows and score the answer after any `<think>` block (canary suite 3); a run that cannot finish says why in the inspector.

### Fixed

- App: retained pages stay inside the window, and training fields keep focus when validation changes the layout.
- Health: runtime checks run in one selected Python within a time limit and say why when they cannot finish.
- Install: a failed Python environment creation stops installation before any package is installed.
- Library: a long verification failure no longer widens the inspector and hides table columns.
- Library: task forms check settings against the engine's limits before Run, the same limits Compare prompt sets use, and speech forms show validation only after input.
- Library: model links from Overview, Prepare, Activity, Run, intake and LM Studio open that model with hiding filters cleared, and a missing model shows a warning instead of selecting another.
- Prepare: the source cleanup choice stays in place while a preview is prepared, so the actions and pipeline track no longer jump.
- Run: Stop server and the toolbar's Unload refuse a model that a hosted comparison's local lane is serving.
- Training: adapter evaluations stay bound to the reviewed prompt, and confirmation is disabled while the cached base is missing.
- Verification: reports are saved before verdicts, and Keep anyway needs a saved override.

## [0.5.0] - 2026-10-12
### Added

- App updates: an installed app updates itself from Settings → Updates (Releases or Nightly), installing only a notarized Developer ID build whose sha256 matches GitHub's digest and moving the previous app to the Trash.
- Builds: distribution builds record their commit and channel in Info.plist, and `make dmg DMG_CHANNEL=nightly` names the image `mlx-workbench-nightly-<commit>.dmg`.
- CI: `signed-dmg.yml` attaches a signed, notarized DMG to each published release and, when started by hand, publishes a `nightly` prerelease from `main` when the app changed.
- Compare: music comparisons with caption, lyrics, duration, steps and seed per prompt.
- Compare: completed runs open A/B inspection in every mode: synced audio and video playback, linked image zoom and pan, and highlighted text differences.
- Compare: human quality ratings sit beside each mode's results (1–5 listening ratings for music), separate from speed.
- Compare: prompt sets in every mode can be created, edited, renamed, removed, copied, searched, reordered and reused from a recorded run, with per-prompt settings, saved input copies, input previews, per-card validation and protection for unsaved edits.
- Lab: controlled experiments with blind video review, adaptive studies, workspace import and a conversion queue, each listed with its status.
- Library: Delete… moves a model to the Trash after a review that rechecks its identity, folders and serving status.
- Runtimes: preconverted MLX models install their declared backend, and serving, verification, comparisons and endpoints select the model's loader automatically.
- Training: text LoRA training is receipt-backed, with retained base-versus-adapter evaluations.

### Changed

- Vendored mlx-agent advances from `b95e972` to `fe315aa`, adding local music
  generation, architecture-selected serving backends, Prism support, and
  shared experiment workflows.
- v0.4.0 DMG installations require a manual DMG upgrade; this release adds
  the installed application's release updater for subsequent upgrades.
- Earlier browser conversion queues can be explicitly imported after the
  old server is stopped; their source and an exact backup are preserved.

- Activity: conversions sit on a timeline grouped by day, each with a stage track, its state once and one action.
- Add from Hugging Face: the window shows the verdict once, key figures, fit on this Mac for the estimated output or selected GGUF file, and an In Library mark before anything downloads.
- Adopt: the recommendation shows its fit on this Mac and a next step, Run… or Add from Hugging Face….
- Clients: a wiring board shows each client's config and the endpoint it points at, and wiring reports zero, partial or full outcomes.
- Compare: results lead with lettered lanes A–D carrying the mode's metric and a bar relative to the fastest, above a prompt grid that shares their columns.
- Compare: run history is a searchable popover grouped by mode.
- Conversion: GGUF projector files are refused before conversion.
- Discover: candidates show a fit bar for this Mac and an In Library mark, and Add from Hugging Face… opens the intake window.
- Health: leads with runtime readiness for Prepare and Run and counts verified models that match this environment.
- Library: each model shows whether it fits now (Fits, Tight, Won't fit), and families have headings with counts.
- LM Studio: the screen lists the MLX models and GGUF files in LM Studio's downloads folder with fit, Run… or Prepare…, and vision projectors as tags.
- Menu bar: endpoint slots are native menu items that start or stop each slot.
- Overview: leads with a model-budget instrument, one next-step action and the conversion flight path.
- Prepare: quantization tiles show each width's output size and fit above a Source-to-Ready pipeline track.
- Reclaim: leads with a ledger of space to review, in quarantine and in the Trash, with unknown sizes labelled.
- Run: lists every running server with Stop or Unload, a memory runway of what is loaded and whether the selected model fits, and one row per endpoint.
- Settings: grouped sections with a ledger of model folders and their sizes, and blocked saves explain why with Fix field.
- Setup Assistant: a step track and "Step N of 4" caption lead each step.
- Toolbar: the conversion badge shows only in-flight conversions and failures not yet seen.
- Training: setup shows the captured request before confirmation, and jobs and evaluations show status, retry and retained results.

### Removed

- Web UI: the HTTP server and browser assets are gone; `make start` builds and opens the native app.

### Fixed

- Release DMGs attached before publication are verified and reused instead
  of rebuilt. Downloads must match the published checksum; the application
  must match the release version, commit, channel, Developer ID team, and
  notarization ticket. Conflicting release assets are not overwritten.

- Adopt: each adoption keeps its own state file, and a failed refresh keeps the last known result.
- Clients: rollback moves a config the wiring created to the Trash only while it is unchanged, opencode configs get `$schema`, and confirmation uses the reviewed model, config, runtime and hash.
- Compare: a failed OpenCode prompt import is reported and leaves existing sets unchanged.
- Conversion: re-running a conversion to the same destination updates only the new attempt.
- Discover: the role picker offers only the roles the agent accepts.
- Library: with no folders configured, the scan includes LM Studio's downloads folder and lists a folder reachable under several spellings once.
- `make install`: installs the agent's lab requirements, and `make pip-audit` audits them.
- Recovery: Library, Health, Discover and LM Studio recover from failed loads, serving ports are validated, and editing Training inputs invalidates the preview.
- Run: preparing Run leaves a verified conversion and its record unchanged and posts no notification.
- Serving status: Clients, Run, Activity and the toolbar no longer wait behind a long agent call.

## [0.4.0] - 2026-10-08
### Added

- Serve presets ("endpoint profiles"): save the current model, runtime,
  port, max tokens, and LoRA adapter as a named preset from the Serve tab,
  then relaunch it in two clicks (Load → Preview & Start). Presets persist
  in their own state file (`serve-presets.json`, schema-validated, atomic
  writes) so neither frontend's config save can clobber them. The tab also
  gains a "Find free port" suggestion, max-tokens and adapter fields
  surfaced from the agent CLI, and a "Copy URL" action on running servers
  (`http://127.0.0.1:<port>/v1`).
- Quarantine lifecycle in the web UI: the Quarantine Area lists what is
  being held, and each row gains a "Delete permanently" action that moves
  the file to the macOS Trash and marks its ledger entry `deleted_at`
  (append-only history kept). The ledger file itself can never be deleted
  and symlinked targets are refused; every purge lands in the audit trail
  (`quarantine.delete`).
- Scan cache (stale-while-revalidate): `/api/scan` now returns the last
  scan immediately (with `cached`/`stale` flags) and refreshes in the
  background, so screens never block on a full signature walk; `?refresh=1`
  (the Rescan button) still scans synchronously. The UI also keeps the
  last-known inventory in `localStorage` so a reload renders models
  instantly, worst case showing a clearly-labeled cold cache.
- Serve tab UX: the model field is a picker fed by converted models from the
  latest scan (repo id or local path) instead of raw free text, and the
  chosen runtime is remembered across visits.
- Web UI: conversion progress banner (`/api/convert/progress`), a live
  Convert tab panel with dismiss and retry, and a Compare Conversions
  redesign (scan-fed model picker, 4-bit / 8-bit / both).
- Native app, Add from Hugging Face: paste a link or `org/name` for a
  conversion verdict before any download; optional converter backends
  (mlx-vlm, mlx-audio, mlx-embeddings, mflux, mlx-video) install into
  isolated hash-locked environments; downloads are confirmed and
  receipt-tracked; the output size estimate is read from safetensors headers.
- Native app model types beyond chat: speech-to-text, classification, image
  generation, video generation, and speculative-decoding drafters.
  Speech-to-text, classification, and image-generation conversions each get
  a Quality Gate canary; image-generation models get a Generate panel;
  drafters are never served.
- Native app ports: Edge0/Audio8-ASR-Infinite (mlx-audio), Laya
  classification (mlx-embeddings, 8-bit only), the Qwen-Image 2.1 recipe
  with its LoRA (mflux), and DeepSeek-V4 DSpark `dflash` drafter GGUFs.
- Native app Compare modes: vision, video understanding, speech to text,
  text to speech, image generation, and video generation; each prompt's
  output is saved under `comparison-outputs/` and the 10 newest media runs
  keep their files.
- Native app Compare decisions: model pickers and filters, reviewed task
  outcomes, **Promote winner** (saves the use-case preference and can swap
  the always-on endpoint), and task-specific model guidance with
  **Use model…** and **Wire into clients…**.
- Native app workflow evidence: capture requests for Claude, OpenClaw,
  OpenCode, and custom harnesses; previewed report import; runtime,
  timing-breakdown, task-quality, peak-memory, and quality-vs-runtime
  charts; **Compare these models** and **Measure this workflow…**.
- Native app fleet endpoints: up to four always-on endpoint slots
  (`endpoint-fleet.json`, migrated once from `endpoint-config.json`) with
  per-slot crash guards, a menu-bar aggregate, a fleet memory budget, and
  role routing through `mlx-agent fleet --port-map`.
- Native app reclaim: task-scoped replacement chains, macOS Trash for
  quarantined GGUF files, and previewed quarantine, Put back, and Trash for
  local MLX model folders.
- Native app source reuse and cleanup: intake reuses ready local models,
  local directories are served by path, downloaded checkpoints go straight
  to conversion, and verified conversions offer source cleanup to the Trash
  with a recovery journal and a guarded restore from Duplicates.
- Native app shell: sidebar navigation, a sortable Library table with an
  inspector, grouping by type and use case, a Prepare progress ring with
  the converter log, a read-only "Web Queue" in Jobs, and completion
  notifications.
- Native app memory: the header shows estimated RAM use, available headroom,
  and serving-model residency with unload controls; new endpoints default to
  Load on request with a 10-minute idle unload and a 2 GB headroom reserve,
  set per endpoint; existing endpoints keep their mode.
- Native app Compare: a quality-vs-runtime workflow chart.

### Changed

- The native app is named MLX Workbench: bundle name, About, menu bar, and
  the DMG volume and app. The executable, bundle identifier, and state paths
  are unchanged.
- The DMG app is a distribution build with no build-machine source path. An
  installed app uses the checkout whose `vendor/mlx-agent` is set in Settings
  for its `.venv` and **Install Runtime…**; in-app updates apply only to an
  app built from its checkout.
- `make dmg DEVELOPER_TEAM=<team id>` ships the Xcode Developer ID export,
  notarized through the signed-in Xcode account and stapled.
- Removed unused web API routes (adopt, wire, sloth, LM Studio import, serve
  metrics, arbitrary-argv CLI) whose panels were already gone.
- `make docs-build` regenerates a stale versioned docs tree in place.
- Vendored mlx-agent `86f5586` → `v0.6.0`: intake, optional backends and
  ports, `convert transcribe|decide|generate|speak|describe|video`,
  `serve start --path|--jit`, `serve unload|policy`, `fleet --port-map`, and
  local source reuse.

### Fixed

- Compare speech-to-text: the built-in "Spoken sentences" clips are
  transcribed with `--language en`; user-picked clips pass no language.
- `vendor/mlx-agent` bumped to fcf0d91: `convert describe` drops special
  tokens from answers (moondream3 no longer starts with
  `<|md_reserved_4|>`).
- `vendor/mlx-agent` bumped to b460e5e: Whisper models whose vocabulary
  has no `<|nospeech|>` (those before large-v3) stop transcribing at the
  end of speech instead of running to the token limit with invented text,
  in Compare and in the speech-to-text canary.
- Native app conversions failed with "[Errno 30] Read-only file system:
  '/.mlx-agent-receipts'": convert start/status commands did not pass
  `--receipts-dir`, so the agent derived its receipts directory from the
  app's working directory (which is `/` for a GUI app). All convert
  invocations now pass the app's receipt directory, matching serve.
- Native app packaging: `make dmg` builds the Release SwiftUI app and
  packages it as a compressed DMG with an `/Applications` symlink, ad-hoc
  signed.
- App icon: the app ships a proper macOS squircle icon (anvil + MLX mark +
  spark + loopback dot), full 16–1024 px ladder in `AppIcon.appiconset`,
  master SVG checked in at `mlx-mac/assets/app-icon.svg`.
- Web Settings saves preserve native-app config keys; unexpected server
  errors return a classified `internal_error` 500.
- Web conversions of a GGUF with an unsupported architecture are refused at
  confirm time (422 `architecture_unsupported`), naming the architecture.
- Native intake: the output directory is scanned once when a root already
  contains it; Prepare status refreshes while a job runs; the bit picker
  re-targets repo destinations; unservable models get no Run action.
- Native watch alerts offer the action that resolves them.
- Native Overview opens the Library for completed non-servable outputs.
- Native toolbar status badges are no longer nested.
- Native agent timeouts and app quit stop the agent's whole process group,
  including media backends it started.
- Native Compare video cells no longer abort the app (AVKit is linked).
- The native login item serves with the checkout's `.venv` interpreter
  instead of `/usr/bin/python3`.

### Security

- P3 hardening: `make pip-audit` joins the PR gates (`.github/pr.yml`) with
  the five transformers 4.x advisories recorded as explicit accepted-risk
  ignores in the Makefile, so only new advisories fail CI; the native app's
  durable stores gain symlink refusal parity with the Python side —
  `JSONStore` refuses a symlinked store file, and Swift `Quarantine` refuses
  symlinked sources, quarantine directories, and restore targets (checks run
  on the unresolved path, matching `mlx_workbench/quarantine.py`).
- P2 hardening: adversarial route tests pin classified 4xx handling for
  type-confused bodies, header spoofing, control-character paths, and
  oversized payloads (the NUL-byte 500 and the boolean string-coercion gap
  they found are fixed); the config key universe is closed — unknown keys are
  rejected on load and refused on save while native premium keys stay
  preserved; state-changing web operations now append to a bounded local
  audit trail (`mlx_workbench/audit.py`,
  `$XDG_STATE_HOME/mlx-workbench/audit.jsonl`).
- Supply chain: `make install` now installs from pinned `requirements.txt`
  (exact versions validated together on Apple Silicon), and a new
  `make pip-audit` target checks the runtime against the OSV database. The
  audit currently reports 5 known `transformers` 4.x advisories; the pin is
  required by mlx-lm's GGUF→HF path (transformers 5 writes incompatible rope
  keys) and is a tracked, accepted risk — see the pip-audit note in
  `requirements.txt` when a 4.x patch release lands.
- Hardened response headers: CSP now pins `frame-ancestors 'none'`,
  `form-action 'self'`, and `base-uri 'none'`; `X-Frame-Options: DENY` added;
  the `Server:` header no longer advertises the Python version.
- Durable writes (`config.json`, `convert-queue.json`) now fsync file contents
  before the atomic rename and fsync the containing directory afterwards, so
  a power loss can no longer leave truncated state under the real name
  (`mlx_workbench/atomicio.py`).
- Concurrent HTTP requests are capped by a bounded semaphore; excess requests
  receive a structured 503 (`server_busy`) instead of unbounded thread growth.
- Timed-out agent subprocesses are now killed as a whole process group
  (`start_new_session=True`, SIGTERM then SIGKILL to the group), so a
  timeout can no longer orphan grandchildren such as in-flight conversions.
- The agent subprocess environment is an explicit allowlist
  (`bridge.agent_environment`): PATH (interpreter bin dir first), HOME,
  XDG_*, HF_*, TLS/proxy basics — never the web server's full environment.
- Symbolic links are refused before every durable write: config saves,
  queue saves, quarantine moves (both source and quarantine dir), and the
  native app's cross-client wiring writes (target, backup, and restore).

## [0.3.0] - 2026-09-09
### Added

- In-app updates in the native app's Settings: two channels — Official
  (checkout the newest `v*` release tag) and Beta (fast-forward to
  `origin/main`). Read-only check previews current → target with a dirty-tree
  count; applying refuses an uncommitted checkout, syncs submodules, and
  streams git output into a log; a "Rebuild & relaunch" action then runs
  `make build-swift` and restarts the app on the new build. Channel choice
  persists across launches.

- Quarantine put-back in the native app: the Reclaim surface lists
  currently-quarantined files from the ledger, newest first, with a
  one-click "Put back" that restores the file to its original location
  (refused with a classified error if the original is taken again; the
  ledger itself stays an append-only audit trail).

- Setup assistant UI dogfood (XCUITest with screenshot evidence) and the
  golden-path e2e bypass for the first-launch overlay.

- First-launch Setup Assistant in the native app: a guided sheet that walks
  agent connection, Python runtime (one-click guided install), and model
  roots, then runs the first library scan. Persisted once completed;
  re-openable from Health via "Run setup assistant again".
### Fixed

- Endpoint port field: a non-numeric or out-of-range port was silently
  coerced to the default port and the endpoint enabled anyway. Invalid
  input is now refused with an error; an empty field still means the
  default.
- Setup assistant wording: the runtime step no longer reads "Install…"
  when the probe already reports READY — the badge carries the state.

- Native app settings save: the second and later saves failed with
  "config.json.tmp couldn't be moved" because `ConfigModule.save` used
  `moveItem`, which refuses to overwrite. Save is now idempotent
  (unique temp + replace-on-existing) and clears stale fixed-name temp
  litter from the old writer.
- Library STORAGE stat: `totalBytes` counted only GGUF sources, so a
  library of pure MLX outputs (HF-cache models) showed Zero KB. Outputs'
  on-disk sizes are now included (deduped by path).

## [0.2.0] - 2026-09-08
### Added

- Web UI modularization: DOM helpers (`dom.js`), API envelope unwrapping
  (`envelope.js`), payload assembly (`payloads.js`), and duplicate-group
  splitting (`duplicates.js`) extracted from `app.js` following the existing
  module pattern, with behavioral tests. Static JS tests now run as part of
  `make test` (new `test-js` target).
- View presentation tests: `HomeNextAction` derivation ladder (Home tab's
  next safe action).
- Serve converted outputs outside the Hugging Face cache: the agent's
  `serve start --path` flows through the workbench bridge, web route
  (`/api/serve/preview|start` accept exactly one of `repo`/`path`), and the
  SwiftUI app (WorkbenchAPI picks `--repo` vs `--path`; serve-status
  comparisons normalize through `ServerInfo.modelIdentity`). Requires the
  pinned mlx-agent with local-path serve support.

## [0.1.0] - 2026-09-07

Initial release. Local loopback UI over the vendored `mlx-agent` CLI, plus a
native SwiftUI app (`mlx-mac`) that layers a full model-lifecycle workflow on
the same agent boundary.

### Added

- Release provenance: this CHANGELOG (Keep a Changelog), a single version
  source of truth (`mlx_workbench.__version__`) mirrored by the Swift app's
  `MARKETING_VERSION` and the docs-release contract, `make version-bump
  V=x.y.z`, and `tests/test_version_sync.py` enforcing the sync.
- PR gates CI: `make test`, `make docs-test`, and `make test-swift` run on
  every pull request and push to main.
- Test hardening: Swift suites for quarantine parity, JSONStore,
  JSONCTolerant, workflow/verification stores, LaunchAgentManager, and
  WorkbenchPython; Python entry-point tests (`tests/test_main.py`).

- Web UI (`mlx_workbench/`): stdlib-only loopback HTTP server with token
  header auth and host allowlist, subprocess bridge to `scripts/mlx-agent
  --json`, and tabs for Scout, Adopt, Convert, Serve, Wire, Doctor, Models,
  Duplicates, Training, and Quantization Profiler.
- Durable FIFO conversion queue: preview-before-run, one job at a time,
  auto-drain, resume on restart, and running state recovered from mlx-agent
  receipts (queue schema 1.1, upgrading schema 1.0 files).
- Move-not-delete quarantine for redundant `.gguf` weights, confined to
  configured model roots, with a JSONL ledger and classified refusals.
- Native SwiftUI app (`mlx-mac`) with a model library built from HF-cache and
  configured roots, workflow-tracked conversions, and persisted UI state.
- Premium feature layer in the native app (specs in `mlx-mac/docs/premium/`):
  - Conversion Quality Gate — every output is served on an ephemeral loopback
    port and probed with a canary suite before being marked verified.
  - Measured Comparisons — prompt-set replay (built-in sets, tool-calling set
    with argument validation, opencode history import) producing measured
    tok/s, TTFT, prompt-token/prefill estimates, and output diffs; results
    feed the RecommendationEngine as local benchmark evidence.
  - Cross-client Wiring — preview/confirm atomic config writes for opencode,
    Continue, Zed, and Aider (LM Studio and Ollama advisory-only) with
    per-file backups, drift re-checks, and rollback.
  - Always-on Endpoint — stable loopback port with crash-loop-guarded
    supervision, optional RunAtLoad login item, and menu-bar status item.
  - Disk Pressure Advisor — ranked reclaim opportunities (stale, superseded,
    cross-root duplicates, HF-cache prune) applied as batched quarantine
    moves.
  - Memory-fit Advisor — fits/tight/won't-fit verdict with suggested max
    context before serving.
  - Model Lineage — read-only provenance timeline per model with staleness
    dimming and Markdown/JSON export.
  - Watch & Regression Alerts — upstream HF watch digests and macOS/MLX
    environment-drift alerts with one-click re-verification.
- Serve HF-cache library models by repo id (`HFRepoID` identity mapping at
  the WorkbenchAPI boundary).
- `make accept-native-gguf RUNTIME_MANIFEST=...` — opt-in, manifest-gated
  real-data native GGUF-to-Run acceptance surface with per-run evidence.
- Versioned, deterministic documentation pipeline (`docs/mlx-workbench`,
  `make docs-test/docs-build/docs-verify/docs-release`) and a
  release-published GitHub workflow that gates on tests and uploads an
  immutable docs archive.

### Changed

- Python resolution centralized (`Services/WorkbenchPython.swift`): env
  override → repo `.venv` → PATH, shared by CLIProcess, RuntimeChecker, and
  the watch fingerprint probe.
- Health surface in the native app narrowed to environment status and
  findings; UX consolidated across Run/Compare/Wire/Library after live
  dogfooding.
- Internal: `server.py` route dispatch is a route table with per-route
  handlers instead of a single `_api` if-chain (behavior verified unchanged
  by the HTTP-level test suite).
- Internal: `AppHost.swift` split — `Config`, `ConfigModule`, coercion, and
  agent health moved to `Services/AppConfig.swift`.
- Internal: the release workflow now derives the expected tag from
  `mlx_workbench.__version__` instead of a hardcoded `v0.1.0`.

### Fixed

- Crash loop from spawning processes on the SwiftUI render path; the watch
  fingerprint probe now answers from a prewarmed cache and degrades to
  "unknown" on the main thread.
- Serve probes use a real model id and read reasoning deltas; live
  comparisons are runnable end to end.
- Conversion/serve integration bugs found by real-data dogfooding; workflow
  store mutations serialized process-wide; rescan after terminal conversion
  status.

### Security

- UI binds loopback only; non-loopback hosts are rejected.
- Job arguments are passed as argv tokens (no shell string execution).
- Quarantine operations are constrained to configured model roots and
  `.gguf` files; nothing is deleted.

[Unreleased]: https://github.com/cavi-ai/mlx-workbench/compare/v0.18.0...HEAD
[0.18.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.18.0
[0.17.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.17.0
[0.16.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.16.0
[0.15.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.15.0
[0.14.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.14.0
[0.13.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.13.0
[0.12.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.12.0
[0.11.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.11.0
[0.10.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.10.0
[0.9.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.9.0
[0.8.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.8.0
[0.7.1]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.7.1
[0.7.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.7.0
[0.6.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.6.0
[0.5.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.5.0
[0.4.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.4.0
[0.3.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.3.0
[0.2.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.2.0
[0.1.0]: https://github.com/cavi-ai/mlx-workbench/releases/tag/v0.1.0
