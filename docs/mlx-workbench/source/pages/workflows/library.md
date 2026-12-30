# Library and Overview

## Overview

Workbench reuses engine processes for read-only checks. After 90 seconds without a request,
an idle process exits. The next check starts it again. Running scans, model servers and
conversion jobs keep running.

- **Workspaces** opens Library (the default), Serving, Compare and Activity (⌘1–⌘4). Select **Library** to clear the model-kind filter.
- **Models** lists model kinds and **To convert** above Model sources, Discover, Convert and Disk space. ⌘5–⌘9 open Overview, Use, Model sources, Discover and Convert; ⌘0 opens Settings.
- **Overview** shows the Mac's model budget, the selected model's progress and [Watch alerts](health.md).

The **Next step** follows the model selected in Library: ready supported models open
Run for a serve preview, sources needing conversion open Convert, and other task
types open their own Library inspector. Missing runtimes lead to repair guidance.
An unavailable selection asks you to choose another model. Active conversions,
verification and workflow failures still take priority. While a scan is running
or has failed, resolve the scan before using selected-model guidance. These actions
navigate or stage a preview; they never start conversion, installation or serving.

## Library

**Library** lists the GGUF and MLX models under your configured roots. The output directory is scanned as an MLX root unless another root already reaches it. Library defaults to table view with customizable, persistent columns and sort order; **View options** beside search switches between table and list, sets **Sort by** and **Columns**, groups by family, list or type, and filters by readiness, verification state, available updates or quantization. **Verify** runs checks on the selected model or opens a batch sheet for unverified and stale models (queued sequentially with **Cancel** support), and **Check updates** checks Hugging Face for newer releases. Workbench remembers these choices.

The search field searches name, path, key and evidence, plus each model's type, sidebar category and use cases: "Image and video", "speech", "tts", "stt", "vlm", "embedding" or "3D" finds those models. Paste a Hugging Face link there and press Return, or choose **Add**, to open intake for that model; **Add** with no link opens intake empty. Opening intake does not download a model.

The sidebar counts and the **Serving** model picker update together when a scan finishes. During a refresh, both keep the last successful scan. A model can move to a different category or become unavailable for serving even if its folder stays the same.

Switch directly between **Library** (⌘1) and **Serving** (⌘2) to keep the current source, search and filters in place. When you switch, the field you were editing stops accepting input. Press ⌘F in Library to resume searching. Opening a different workspace releases the two pages.

In a flat list, use ↑ and ↓ to move between models and update the inspector. Short searches in small lists can filter the rows already on screen. Families with multiple variants keep their disclosure controls. Backspacing can restore a recent result when the scan, filters, grouping, sort order and fit context still match. While a search is pending, the previous result stays visible with its actions disabled. The new rows and selection appear together.

The **Source** menu offers **All local models** and each saved model host, including Ollama, LM Studio and ComfyUI. Host choices use their saved identity and show their provider; connections with matching names and providers include their address to distinguish them. Adding, editing or removing a saved connection updates the menu. **Hosted models** opens host selection and connection setup. The separate **Local files** group contains **LM Studio files**.

Switching sources preserves the main table's filters and selected model without refreshing a host, changing configuration or starting conversion or serving. Selecting a host shows that exact connection. If it is removed, Library returns to hosted selection rather than displaying another host.

**Show in Library** on a source model opens **All local models**, clears search and readiness/quantization filters, and selects the model in the inspector. This explicit reveal leaves column and grouping preferences intact.

In table view, the columns are:

| Column | Meaning |
|---|---|
| Name | The model's folder or file name |
| Type | What the model produces: **Text**, **Vision**, **Image**, **Video**, **Music**, **Voice**, **Transcription**, **3D**, **Embedding** or **Classifier**; a family of several kinds reads **Mixed**. A flask marks a model with experimental inference, named in its tooltip |
| Size | Bytes on disk |
| Fits | A bar for the share of the memory budget the model needs at the selected context; the tooltip says **Fits**, **Tight** or **Won't fit** against current available memory |
| Verified | **Serving** while a local server runs the model; **Queued** while waiting in the verification queue; otherwise the canary verdict (**Verified**, **Failed checks**, **Kept anyway**, **Verify again**, **Verifying…**, **Unchecked**) or readiness (**Needs Conversion**, **Needs Runtime**, …) |
| Role | The serving role assigned to the model, if any |
| Update | Whether a newer upstream release was detected on Hugging Face (**Update…** opens the update review sheet) |
| Quant | Declared bits or quant type; configurable from **View options → Columns** or the column header menu |
| Source | Where the model lives (**Managed**, **HF Cache**, **LM Studio** or **Local**); configurable from **View options → Columns** or the column header menu |
| Modified | Newest file change on disk, including MLX folders and Hugging Face cache snapshots; configurable from **View options → Columns** or the column header menu |

Columns collapse as the window narrows. On a wide window, model details appear alongside the list and can be hidden with **Inspector**. In a narrow window, select a model to open its details sheet. The footer gives the model count, storage and reclaimable space. **Refresh** rescans; a failed scan offers **Retry scan**.
Managed downloads display their repository, checkpoint and shortened revision in Library and Served Models.

Scans stay within the selected model locations and managed output folder. A missing or unreadable root is reported separately while readable roots keep their results. Empty root lists do not enable automatic searches of other model folders.

Opening Library during startup shares the initial scan. **Refresh** reads the folders again, including model changes inside existing folders. The table and inspector stay visible while Workbench prepares the updated rows in the background. Their actions pause briefly while the rows, selection and footer update together. A cancelled refresh keeps the previous inventory. Repeated requests never run overlapping scans.
The last successful inventory stays visible during retries. A retry clears the
previous scan error while it runs. If scanning times out repeatedly, check the
model folders in **Settings** for unavailable drives or unnecessarily broad folders.

When a scan finds no models, **Add from Hugging Face…** opens intake for review,
**Open Settings** lets you choose model folders, and **Scan again** refreshes the inventory.
Opening intake does not download a model. If search or filters hide existing models,
**Clear search** and **Clear filters** reveal them without adding another model.

### Model details

The inspector groups the model’s type, quantization, size, readiness and next
action. It shows known runtime or backend information and explains why a model
needs preparation. Ready chat models offer **Chat** to open a persistent
conversation. Ready task models offer **Use** for their typed task workspace.
**Serve** opens the server preview and
**Compare** selects the model for comparison. See [Use models](use.md).

**Memory** shows the model against this Mac's budget and the space left at the
selected context. **Measured** lists the recorded speed, whether the canary suite
verified the current files (offering **Verify now**, **Queue**, **Cancel** and **Keep anyway** controls for unverified or failed models, and moving **Re-verify** inside the expanded **Verification** disclosure once verified), **Upstream** update status (**Check updates…** / **Review update…**, automatically clearing stale update badges when a check confirms the model is current), and the port of a server running the model. **Verification** honors a configured **Splash** or **Strata** endpoint runtime automatically, offers **Verify with Splash** for text or vision architectures without a built-in MLX-LM/MLX-VLM backend, retries transient server preload responses, surfaces server HTTP error messages directly, and stops temporary verification servers on completion, error, or cancellation.

**Inference** lists the runtimes and options the model can use beyond its default,
each with where to choose it. Experimental ones carry a flask:

| Option | Models | Where |
|---|---|---|
| Splash (experimental) | Quantized MLX models of a family Splash serves, as the scan reports it; prepared Strata profiles | **Serve with Splash** opens **Start now** with **Text · Splash** selected |
| Strata | Prepared Strata profiles | **Serve** |
| Prompt text reuse | Text models | Run's inference settings |
| M5 prompt processing (experimental) | Q4 text models on an M5 Mac | Run's hardware acceleration |
| Image feature reuse | Vision models | Run's inference settings |
| Experimental reuse | Video and 3D models | The task panel |
| Sound effects from music (experimental) | Music models | **Open Settings** → Serving |

The list names what applies to the model's type and format. The engine still checks
eligibility when Run or a task previews the work.

In wide windows, the first selected model opens the inspector beside the table.
In compact windows, selecting a model opens its details in a sheet. Use
**Inspector** beside search or ⌥⌘I to hide or show details. A ready task model's
panel sits directly under **Use**, **Serve** and **Compare**, ahead of **Memory**,
**Measured** and **Inference**; each inference option reads name, description, then
its action. A vision-language model's image task folds under **Run a task**. Expand **Model details** for paths,
runtime and other technical facts, including a speculative-decoding drafter's
target. The inspector also holds:

- **Repair runtime…** reviews a missing backend for a model with a file signature. **Return to model** rescans and opens the same model.

- **Model lineage**: a provenance timeline of source, converted, verified, benchmarked, served, wired and quarantined events, built from the records the app already keeps. Each event lists its details as labeled rows. Events whose model signature no longer matches are dimmed. Export it as Markdown or JSON.
- **Measured performance**: throughput and first-token latency aggregated from past comparisons. Classification models list their completed classification comparisons, newest first: the prompt set, when it ran, the share of expected answers this model matched and every other lane's share, including System One models from Hosted & mixed runs. **Review** opens a local run in Compare.
- **Generate image**, for ready image-generation models: enter a prompt and use the displayed defaults, or adjust dimensions, steps and seed in **Advanced options**. Completed output is retained with its task and can be inspected or exported as a verified PNG.
- **Understand image**, for ready vision-language models: choose a local image and ask a question. The engine retains a verified input copy with the task; the result shows the full answer and input image.
- **Classify**, for ready classification models: a test set and entry, or a custom state description and questions with choice, score or probability answers. A fresh panel opens on the first built-in set's first entry, so **Start** runs without typing. **Score on this set** opens Compare with this model and the chosen set selected, without starting a run.
- **Generate music**, for ready music models: caption, optional lyrics, duration, steps and seed, with playback of completed audio.
- **Transcribe audio** and **Speak text**, for ready speech models: transcription from a selected local audio file, or text-to-speech with optional voice, speed and language settings.

Models needing conversion offer **Convert to MLX** as the main action. **Verify
now** runs the canary suite for a ready model; when a run cannot reach a
verdict, the **Verification** section says why. For a text LLM it
also lists **Agent tools**: the protocols the model is agent-ready for and each
failed check ([Agent readiness](prepare.md#agent-readiness)). **Reveal in Finder** and **Copy Path** are in the model's action menu.

**Select for Compare** is available for ready chat, speech, music, image, video, 3D and classification models. It opens the matching comparison mode and selects the model without starting a run. Run offers chat endpoints and typed model-job endpoints for supported standalone model types. Runtime restrictions take precedence over task labels: Strata supports Chat only.

**Serving defaults** in the model inspector edits the model's inference settings and load-on-request
choice. **Review** lists the endpoints that follow the defaults and the running ones that
restart on **Confirm and save**; **Clear defaults** removes them. See
[Model defaults](run.md#model-defaults).

### Local inference tasks

For completed classification and music tasks, [reuse a task recipe](use.md#reuse-a-task-recipe)
to carry the inputs into another draft or record a review of the verified result.


**Run on** selects a **One-off run** or a running typed model server. Both use
these task forms. Choosing a destination retains the draft and starts no work.
A server run uses that endpoint's existing model worker and memory policy;
it never launches a separate one-off worker. **Run a task…** in Serving opens the
same form with that server selected.

Server jobs show their engine-owned job folder. Verified history stays bound
to the original model, port, process and inference-key identity. A replacement
server on the same port is a separate destination. Recorded sessions remain
available in the destination picker after restart; status, result verification,
playback and export read the original task store. Cancellation requires the
original running endpoint and its matching inference API key. A busy response
keeps the draft for an explicit retry; Workbench does not queue it.

If a server submission loses its response, further submissions to that session
stay blocked across app restarts. Refresh can discover accepted jobs but does
not submit again or remove the block. Review **Recent tasks**, then use
**Allow another submission…** only after checking any active job. Confirmation
enables another explicit Start; it never retries or cancels a job.

Choose a ready model and fill its task form in the inspector. **Start** submits
one task to the engine and shows its ID and state. Editing inputs does not run
the model. If the engine is busy or its backend is unavailable, the form keeps
your inputs and shows the error.

For a one-off run, the **Activity** button in the window toolbar shows the
current state and elapsed time even after you leave the inspector. Select it
to see the run in Activity. When the engine reports generation steps,
Workbench shows completed steps and the measured step rate when available.
Activity estimates the percentage and time remaining while a current report
shows generation in progress. Runs without step counters still show elapsed time.

Workbench keeps **Start** unavailable while it knows a one-off run is
starting or running. When status is slow or unavailable, Workbench also
checks the engine's recent task records for a completed outcome. Activity
keeps showing the last known state until it confirms the outcome. If a status
check fails, use **Retry inference status** to check again. If startup discovery fails,
the Activity toolbar's **Refresh** also retries discovery. A failed task
shows the engine's recorded error. A successful task can open its verified result.

If a one-off start loses its response, refresh **Recent tasks** before trying
again. When the engine's history is too short to confirm the start, review the
visible jobs and use **Allow another submission…** once no known job is active.
Confirmation re-enables **Start** for an explicit retry.

If the selected engine does not support the task, **Open Health…** takes you to
the setup assistant action. In the assistant, **Use bundled engine…** offers an
explicit preparation and confirmation step. Your task inputs stay in the form; try **Start** again after
selecting a compatible engine. Passing a model's verification check does not
establish that an older engine supports durable tasks for that model.

For **Classify**, **Test set** lists the built-in classification sets first,
then classification prompt sets saved in Compare, then **Custom**. **Entry**
loads one prompt's state and questions, including choice option descriptions;
expected answers stay with the set. Editing any field switches the set to
**Custom** and keeps the values. For a custom request, describe the **State to
classify** and add at least one question with instructions. Choice questions
use two or more labels, each with an optional description; score questions
use two or more ordered level descriptions. A probability question (`noul`)
can include descriptions of its false and true outcomes. Validation messages
appear after an edit or a start attempt. Results show the
model's returned answers, probabilities and score legend when available.
Missing fields remain unavailable. These are model predictions, without
ground-truth checks or an automatic quality verdict. To grade models against
expected answers, use [Compare's Classification mode](compare.md#classification).

For **Generate music**, enter a caption and optional lyrics. Blank lyrics mean
instrumental music. Defaults are 15 seconds, 30 steps and seed 42. ACE-Step
Turbo defaults to 20 steps. The engine
accepts captions up to 2,000 characters, lyrics up to 10,000, duration above
zero through 360 seconds, and seeds from 0 through 4,294,967,295. The step
limit is 20 for ACE-Step Turbo, 64 for other ACE-Step checkpoints and 30 for
mlx-audio music models.
Completed tasks offer WAV playback and recorded generation settings. A valid
audio file does not establish musical quality. Playback stops when you leave
the inspector or select another model or task.

For **Transcribe audio**, choose a local WAV, FLAC or MP3 file and optionally
enter a language code. The engine records a verified copy with the task before
accepting it; later reuse reads that retained copy. Completed results show the
full transcript and the input's recorded digest.

For **Speak text**, enter up to 2,000 characters and optionally set a voice,
speed (0.5–2) or language code. Leave those controls blank to let the engine
apply its defaults. A
completed result exposes a verified WAV for playback and export. Workbench
does not assign an automatic quality score to speech output.

For **Generate image**, enter a prompt of up to 2,000 characters. New requests
default to 1024 × 1024 pixels, 40 steps and seed 42, shown above **Advanced options**.
That disclosure lets you set width and height (multiples of 16 from 256 to 2048),
steps (1–100) or seed. Clearing a setting leaves it to the engine planner.
The completed task
shows the verified PNG and supports PNG export. For **Understand image**, choose
a local image and ask a question of up to 4,000 characters. **Advanced options**
sets max tokens (1–4096), temperature (0–2) and max pixels (up to 100,000,000);
blank values leave these to the engine planner.
The engine records a retained image copy before accepting the
task. The completed view shows that verified image and the full returned
answer. Both task kinds appear in Recent tasks and can reuse their recorded
request when the matching Ready model is available.

For **Generate video**, enter a prompt of up to 2,000 characters and optionally
set width and height (64–1920), frame count (1–241), whole frames per second
(1–60), steps (1–100) or seed. Blank settings are left to the engine planner,
which also checks the model's size alignment and frame grouping. The completed
task offers verified MP4 playback and export. For
**Understand video**, choose a local MP4, MOV or M4V file and ask about its contents. Advanced
options set frames per second (0.1–8), temperature, maximum tokens and maximum
pixels, with the image limits above; blank values leave these to the engine planner. The engine retains a verified
copy of the input with the task, and completed results show that video and the
full returned answer. Video tasks appear in Recent tasks and can reuse their
recorded request when the matching Ready model is available. Video playback
stops when you leave the inspector or select another model or task.

For **Embed text**, add 1–128 text entries, each containing at most 32,768
characters. Entries can contain multiple paragraphs; their order is preserved.
**Advanced options** sets the maximum token length (1–8192; blank uses 512).
Completed results show the vector count and dimensions. **Export vectors** saves
verified JSON without the submitted text or local model paths. The model's
trained pooling and normalization are retained; this operation accepts text only.

For **Generate 3D mesh**, choose a local PNG, JPEG or WebP image. The engine
retains a verified input copy before accepting the task. Leave **Advanced
options** blank for the model's defaults, or set steps (1–100), seed, resolution
(16–4096), guidance (1–20) or maximum faces (1,000–10,000,000). The engine checks
the chosen model's supported resolutions. Completed results show an interactive
GLB preview: drag to rotate and pinch to zoom. Scrolling moves through the
task details. Meshes above 100 MB keep verified export available without loading
preview geometry. Expand **Input image** to inspect the retained source. **Export GLB** rechecks the recorded
size and digest before saving the mesh; missing or changed outputs
are refused. Embedding and mesh jobs share Recent tasks, cancellation and
identity-checked Reuse with the other local tasks.

Each form names an out-of-range value and keeps **Start** unavailable until it is
fixed. Compare prompt sets apply the same limits.

New engine task kinds do not disable the task forms Workbench already supports.
Start checks the selected kind's request and run schemas. An incompatible
contract identifies the affected kind or schema and retains your draft while
you select a compatible engine in Health.

**Recent tasks** in the inspector shows the selected model's tasks. Choose
**Recent tasks** beside search to see recorded results even when their model
is no longer in the Library. The list contains at most the engine's 100 most
recent records. Failed refreshes
label the last known data and offer Retry.

The engine retains accepted inputs, task records and output files; agents
using the same engine store can inspect the same task IDs. Closing Workbench
does not cancel a task. Reopening refreshes its state without starting it
again. **Cancel** requests that the engine stop the identified task; its row
remains active until the engine reports a terminal state. If Start loses its
response, **Start outcome unknown** offers Refresh without automatically
resubmitting the request or guessing its task ID.

**Reuse** verifies the retained request and fills a new draft without changing
the original task or starting another one. It requires the matching model to
be ready and unchanged. Missing or changed request files prevent reuse;
recorded results remain readable. Result and audio files are checked before
display, playback or export. Missing or changed outputs show an error and do
not trigger generation.

Video and 3D tasks that another client started with conditioning inputs (an
image or audio for video; view images or a guide mesh for 3D) open with their
results and list those inputs. **Reuse** is unavailable for them.

**Result JSON** expands the complete recorded payload. **Export result** saves
verified result data and metrics while omitting request, source-path and artifact
references; **Export WAV** saves a separately verified audio output.
Private input content is not included by default. Workbench does not delete
engine task artifacts, and Compare's ten-run media retention does not apply
to these tasks. Use [Compare](compare.md) for matched model runs and listening
ratings.

#### Media performance and memory

Video and 3D task forms offer **Performance & memory**. **Standard** is the
default. The engine offers **Experimental reuse** only for single-model Wan2.1
text-to-video and TripoSG; other architectures keep Standard available.

Reuse can change frames or geometry. Its **Feature-cache allowance** accepts
8–4,096 MiB and starts at 256 MiB. This allowance is separate from model weights
and allocator memory; it does not cap the process's total memory. If the required
feature cache exceeds the allowance, the engine uses full computation.

Adaptive jobs use **Review job**, then **Generate**. Review preserves the exact
request and binds it to the model config. Changing settings or the model config
requires a new review. Cancelling review does not submit a job.

Results distinguish requested settings from reported full/reused step counts,
feature-cache usage, fallback and elapsed time. Missing telemetry remains
unreported. Completion and step reuse do not establish equivalent quality or a
measured speedup. **Reuse** restores the settings; **Export request…**, inside
Result JSON, copies the verified engine request. The result export keeps reported
reuse telemetry. Exporting a request does not copy model weights or input media.

### Model actions and removal

Right-click a model to open its available actions. **Use** opens a work session, and **Serve…** opens the serving setup for a ready model. **Manage serving** opens its linked service in Serving when the target is unambiguous. For a single eligible service, **Unload model…** opens the existing review before releasing its weights. Models that need conversion or runtime repair offer those actions instead.

**Move to Trash…** reviews the model and its path before moving it to macOS Trash. Confirmation rechecks its identity, folders and serving ownership. If removal is unavailable, open **Serving Doctor** or expand **Details** to inspect the reason. Recheck connections, resolve any remaining issues, then retry removal yourself. Trash keeps the disk space until you empty it. For quarantine with restore, use [Disk space](reclaim.md).

### Task types

The engine labels each model with a task type. The type decides what the app offers.

| Task type | Serving and Monitor | Quality gate canary | Compare modes |
|---|---|---|---|
| Text LLM | Yes | Served canary prompts | Chat |
| Vision-language | Yes | Served canary prompts | Chat, Vision, Video understanding |
| Speech-to-text | No | Transcribes a synthesized sentence; passes at 25% word error or less | Speech to text |
| Classification | No | Routes a billing ticket to billing as a refund request | None |
| Image generation | No | Renders a fixed prompt at 512×512 and checks the image is not blank | Image generation |
| Text-to-speech | No | None | Text to speech |
| Music generation | No | None | Music generation |
| Video generation | No | None | Video generation |
| Embedding, other | No | None | None |
| Speculative drafter | Never | None | None |

Drafters such as llama.cpp `dflash` or `eagle3` GGUFs borrow their target's embeddings and output head, so they are never served on their own. Drafters without a conversion port and unattached vision projectors appear as **Companion**. **Convert base model…** appears when the companion identifies one matching, pending GGUF in its folder. A projector opened this way must appear in the conversion preview before you can confirm. **Get base model…** opens intake when the scan identifies a base repository or the repository containing the projector bundle.

## Model sources

**Model sources → Server models** lists model inventories across saved and detected local providers. Search, filter by provider, and use Sort to order the catalog by model, provider, or status. Each model shows its type as a colored icon and tag in its sidebar kind's color: the Library scan of its files when one matches, otherwise the type its serving runtime or provider reports. The key above the list counts models per kind; models whose provider reports no type count as **Type not reported**. Select a model to inspect each connection’s state and API address, and copy the address from its details. In a narrow window, choose **Connection details** to open the inspector. Use **Add provider** to connect another server and **Connections** to edit existing connections. Refresh reads inventory without loading or downloading weights. Matching Ollama tags with the same reported digest appear once, with each connection listed in the details. Ollama tags reporting remote execution appear as Cloud in the provider inventory and are excluded from local Sources. Connection issues appear in the toolbar; stale observations are labeled as last seen.

**Model folders** lists the managed destination and registered GGUF/MLX folders. A folder registered for both formats appears once. Existing caches stay in place. **Browse local files** opens Library, **Review duplicates** opens Disk space, and **Manage folders…** opens the existing location settings. Provider inventories are not summed as physical disk usage: several servers can reference the same files, and model-list APIs do not necessarily report their cache paths.

## LM Studio files

Choose **LM Studio files** in the Source menu's **Local files** group to list models in LM Studio's downloads folder from the last Library scan; it does not scan on its own. This filesystem shelf is separate from a saved LM Studio server connection. The folder comes from `downloadsFolder` in `~/.lmstudio/settings.json`. The view states, per format, whether the last scan reaches that folder. Existing saved LM Studio navigation opens this shelf inside Library.

Two lanes are ranked by fit:

- **MLX**: models that run as they are; **Run…** opens Run.
- **GGUF**: files that need converting; **Convert to MLX…** opens Convert, or **Run…** when a converted output already exists. Split GGUF files are summed; vision projector files appear as tags.

The fit summary shows **fit unknown** until the MLX models have fit estimates. A partial set of estimates is labeled **known to fit**; a complete set uses **fit now**. Zero is shown only as the known count, never as a substitute for unavailable estimates.

The screen never writes configuration. When the scan does not reach the folder, add it to your roots in Settings.

## Hosted models

Choose **Library → Source → Hosted models**, then **Add host…**. Presets cover Ollama, LM Studio, ComfyUI and llama.cpp; **OpenAI-compatible** accepts other local servers exposing a model-list API. **System One** connects to decision servers that implement TypeSafe's System One API, such as Kev's `kev.serve` (default `http://127.0.0.1:8008`). Enter the server's HTTP or HTTPS loopback address, including its port. A trailing `/v1` is accepted. Remote addresses are not supported. Optional API tokens are stored in macOS Keychain, separately from the saved connection.

The editor shows invalid names or addresses before Save. **Test connection** is
optional: it reads the selected provider's model inventory using the entered
replacement token, or the saved token when replacement is off. Authentication
and missing-API errors offer guidance without showing server response bodies.
A successful check shows the reported model count and check time; it does not
test generation or establish that a model is ready to run. Editing any connection
field or token clears the result. **Cancel check** stops waiting for a result.
Testing never saves the host, changes Keychain, loads a model or publishes the
inventory to Library. **Save host** remains the explicit persistence action;
you can save a valid connection without testing it, then use **Refresh** later.

**Refresh** reads inventory without loading models, generating outputs, downloading weights or changing the host's configuration. The shared serving inventory periodically refreshes local saved and discovered hosts while Workbench runs. **Refresh** is also available manually. A failed refresh retains the previous inventory with its capture time and an error. Editing an address or provider clears that connection's cached inventory. Removing a connection leaves the host and its models untouched.

Failed refreshes distinguish authentication, missing API and connection errors.
**Retry refresh** rereads only the inventory. **Edit connection…** opens the saved
provider, address and token controls; Cancel preserves the connection and error.
When no prior inventory exists, the error says so. Retained inventory is dated
evidence and does not establish the host's current state. A successful refresh
replaces it and clears the error. Recovery actions never start generation.

The table shows model identifiers, available or loaded state, parameter size, quantization and file size where reported. Select a row and expand **Reported model details** for context, memory, capabilities and digest. Missing metadata is **Unknown**. Reported model memory is separate from whole-device memory; model context limits are separate from loaded context.

- Ollama lists installed tags separately from **Reported running models**. Expand that disclosure for each running model's digest, host-reported memory and loaded context, including weights absent from the installed tags or with a different digest. Warnings identify these differences. Running allocation size is not disk size. Maximum context and capabilities require an explicit model-details read.
- LM Studio uses its native inventory API, with compatibility fallbacks for older servers. Multiple loaded instances with different contexts have an unknown loaded context.
- ComfyUI lists model files by category, plus reported device and version information. File availability does not establish whether a model is loaded. Unsupported categories can produce a partial inventory with a warning.
- llama.cpp and compatible servers expose their advertised models. Additional metadata is shown only when reported; names never establish capabilities or identical weights.
- System One servers list their decision models with the reported base model. These models answer typed questions only: they appear in classification comparisons, never in text comparisons, and offer no unload action.

For ComfyUI, expand **Reported device memory** in the host inventory or the Memory panel's **Saved model hosts** section. Refresh reads each device's reported free and total bytes with a separate capture time. Missing or invalid values are **Unknown**; a reported zero free-memory value remains zero, and an empty device list says **No devices reported**. Opening the disclosure uses cached readings without contacting the host.

MPS and CPU readings describe shared system memory and overlap system headroom. Other device types retain their host-reported readings. Devices are never added together; these values do not measure per-model allocation or memory released by cleanup. A reading describes its capture time, independently of inventory and queue activity.

For an installed Ollama tag, select its row, expand **Reported model details**, then choose **Read model details**. This reads the selected tag's reported capabilities and its architecture's maximum context, with a separate read time. Loaded context remains the current running allocation. Missing fields are **Unknown**; an explicitly empty capability list is **None reported**. The action requires a reported digest and checks that the installed digest matches before and after the metadata read. These are dated host observations, not an atomic runtime snapshot.

The read refreshes inventory and publishes the selected model's details only after the final identity check. Failed reads retain the previous dated inventory. Ordinary **Refresh** replaces inspected metadata with the basic inventory; read details again when needed. Selection and disclosure expansion perform no metadata requests. Reading details does not generate, load, unload or download models.

**Compare…** sends the selected model to the **Hosted & mixed** comparison setup without starting a run. Text models can be compared with ready native models. System One decision models open a classification comparison, alongside ready native classification models. ComfyUI image comparisons require checkpoint models and an explicitly imported API workflow. Host inventories remain separate from local scan, conversion, verification and reclaim state.

### Release host memory

The toolbar memory panel also lists saved hosts and their dated residency and activity readings. **Open host** selects the corresponding connection here; the refresh button beside each host reads only that host without loading or unloading models.

Ollama's memory summary includes locally running models even when installed tags differ. Models reporting remote execution are labeled Cloud and excluded from local memory and unload actions. A successful empty running list reports zero; a failed or malformed list leaves residency unknown. Running-only weights do not become comparison candidates or unload targets. Use Ollama to manage weights absent from or different from the installed tags. Workbench unload still requires a loaded installed tag with the same digest.

Select a model reported as loaded, then **Unload model…** for Ollama or **Unload instance…** for LM Studio. LM Studio requires its native loaded-instance identities; when several instances are loaded, choose the exact instance first. Inventory without those identities cannot authorize unloading. ComfyUI offers **Free host memory…**, which requests cleanup of all cached models on that host, independently of the selected checkpoint. llama.cpp and generic OpenAI-compatible connections do not offer a supported unload action.

The review shows the target, host address, activity and check time. ComfyUI reports running and queued jobs. Ollama and LM Studio remain **Activity unknown** because their public inventory APIs do not report other clients' active requests. Missing or failed activity checks never imply idle. Busy, queued and unknown activity carry a warning; **Cancel** or Escape sends no memory-release request.

Explicit confirmation checks the target and activity again. Changed activity or model details require renewed confirmation. Activity is a snapshot; another client can start work after any check. Workbench blocks memory operations during its active comparisons and blocks host edits while an operation is in flight.

The action uses the host's memory-management API. It never deletes model files, quits the application, clears queues or interrupts shared jobs. ComfyUI cleanup may be deferred until work finishes, and later jobs can reload models. Ollama and LM Studio unload requests may affect other clients using the selected model or instance.

Workbench refreshes inventory after a request and distinguishes acceptance from observed unloaded state. ComfyUI does not expose cleanup completion, so acceptance does not establish released memory. Failed readback retains the dated inventory and reports that the effect could not be verified. A connection failure after submission can leave the outcome unknown; requests are never automatically retried.

### Serving connections

The selected model’s inspector shows **Serving · N** when N observed local services use its exact known local paths. It opens Run, where **Served models** lists each service with provider, endpoint, residency, model location and receipt location when reported; the inspector itself no longer lists them. A provider that does not report a file path or loaded state is shown as unknown. Listing a model does not imply that its weights are loaded.

Vision projector GGUF files appear as **Projector**. Their details show the base model and its declared size when present in the header. A declared base size is not the projector’s measured parameter count. Projectors run beside a matching base model, not independently. A projector attached during its base model's conversion is **Ready**, lists that MLX model under **Outputs**, and offers **Open converted model**.
