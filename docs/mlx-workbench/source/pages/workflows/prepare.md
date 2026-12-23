# Convert and verify

**Convert** turns local source weights into an MLX model. Every conversion is previewed before it runs, and supported task types are verified before they are marked ready.

## Preview a conversion

1. Choose a source: from Library (**Convert to MLX…** for weights that need converting, **Convert to MLX** for other models that are not ready), LM Studio, the Add from Hugging Face window, or **Choose in Library**.
2. Review any linked outputs and related ready models already in Library. These are suggestions for inspection, not automatic replacements; **Open in Library** shows the selected model. Choose **Output precision**. Supported MLX-LM and GGUF models offer FP16 or FP32 and 2, 3, 4, 5, 6 or 8-bit quantization. A model-specific converter can offer fewer choices; only reported formats are shown. Some optional converters offer **Unquantized** at source precision instead of FP32. If an older engine does not report capabilities, only its legacy 4 and 8-bit choices are shown; update it for current choices.
   - **Source precision limits and double-quantization guard:** When the source is already quantized (for example a `Q4_K_M` GGUF or a packed MLX/HF checkpoint), Convert displays the detected source precision and greys out output widths higher than the source bit width (converting a 4-bit GGUF cannot produce 8-bit or full-precision weights and is refused by both Workbench and the engine). Default selection clamps to the highest valid width for that source. Allowed widths show a **Re-quantize** warning card advising conversion from full-precision (`FP16`/`BF16`) weights or a published MLX build, with one-click buttons to switch to higher-precision local sources in your Library, open the upstream base repository or source GGUF repository in Intake, or search **Discover** for full-precision or MLX builds. Proceeding with double-quantization requires ticking the explicit confirmation checkbox before **Preview conversion** or **Confirm conversion** is enabled. The selected output summary shows size and fit when known.
3. **Preview conversion** asks the engine for a plan: the exact command, output path and a preview hash. GGUF outputs use a same-directory name ending in `-MLX-<bits>bit`. A different precision uses a different destination; an occupied destination is never overwritten. Choose **Change precision** after previewing to clear the old preview before selecting another format.
4. Choose whether to move the original source to the Trash after verification. The choice you see is the one recorded. A source outside the model folders in **Settings** cannot be moved, so the choice is off and says the original stays.
5. **Confirm conversion** runs exactly the reviewed plan.

Convert follows the job while it runs: a progress ring tracks bytes written against the intake estimate (indeterminate while the converter loads), and the job log sits in a collapsible section. Only one conversion runs at a time.

## The quality gate

After a fresh scan confirms the output, the conversion quality gate runs the canary for the model's task type:

| Task type | Canary |
|---|---|
| Text LLM, vision-language | Served on a temporary loopback port with reasoning switched off where the chat template allows; answers canary prompts, scored on the answer after any `<think>` block |
| Speech-to-text | Transcribes a sentence synthesized with `say`; passes at 25% word error or less |
| Classification | Answers a billing ticket that must route to billing and read as a refund request |
| Image generation | Renders a fixed prompt at 512×512 and must write a non-blank image |

A pass marks the workflow **verified** only after its report is saved; a failure marks it **verification failed**. If the report cannot be saved, the output remains complete but unverified, the storage error is shown and no new verdict is published. Resolve the storage problem before retrying verification. **Keep anyway** also requires its override to be saved before changing the workflow. Task types without a canary complete without one. Turn the gate off in **Settings → Advisors → Verify conversions**.

A notification announces each terminal state: completed, verified, verification failed or failed. Restoring state at launch never notifies.

### Agent readiness

After a text LLM passes, the gate checks whether coding agents can use it. It serves the model through a temporary JIT gateway, with reasoning off and temperature 0, and runs one tool-call round trip through each agent protocol: Chat Completions, Anthropic Messages and OpenAI Responses. The model must call `get_weather` with arguments that match its schema and a call id, then answer with the tool result; agents return results by that id. One more request checks recall at the start of a 16,384-token prompt, the size of an agent's opening request. A model is agent-ready for a protocol only when its round trip and the context check both pass.

Convert and the Library inspector show the result under **Agent tools**, with each failed check and its reason. Agent readiness is saved on the verification report for the same bytes and never changes the verified or failed verdict. A changed model file makes it stale with the rest of the report.

## Activity

The **Activity** toolbar button shows conversion progress by stage, the queue
count, verification, comparisons and failures that need attention. Select it
from any page to see the full Activity view. Conversion status continues to
update while Workbench runs, including when viewing another page. After a
status error, Workbench keeps the last known state and retries at a slower rate.

**Activity** puts active comparisons and in-flight conversions before older records. Study and training work that is queued, running, failed or in an unknown state stays prominent; successful and cancelled jobs remain in expandable history. Failed conversions appear under **Needs attention**. Other conversion records stay grouped by creation day. Each conversion has a stage track, its state and one action.

Empty study and training sections are omitted. Their status failures stay visible with the latest available records, rather than appearing as empty history. **Open Experiments** and **Open Training** lead to their full workflows.

**Refresh** reads conversion, serving, study, training and queue status without starting work. A successful conversion read does not clear a training failure. If serving status is unavailable, existing server rows are labeled as last known and Activity does not claim that no server is running.

- Confirmed conversions are written to a durable queue before launch and drain first in, first out.
- Actual running state comes from engine receipts, never from the queue alone.
- **Run next** reconciles receipts and starts one pending item when compute is free.
- **Retry** reuses the reviewed plan. Moving a queued item with ↑ and ↓ does not approve a new plan.
- Failed launches keep their error and remediation.

The engine owns the shared conversion queue. It is collapsed when empty; queued records or a queue error keep it visible. **Import existing queue** adopts a `convert-queue.json` from an earlier Workbench installation into that engine queue. Stop the previous queue worker before importing so it cannot start conversions from the preserved source queue. Import preserves the source file and an exact backup, and refuses invalid state.

## Clean up the source

A verified conversion can reclaim the files it was made from. Convert's **Preview source cleanup** and Disk space's **Original sources after verification** list eligible originals: receipt-owned GGUF files, or Hugging Face cache repositories with a single revision. Changed outputs, active or preferred models, other revisions and blobs shared with other models are protected. **Move originals to Trash** moves only what the preview showed. See [Disk space](reclaim.md) for restore.

## Run from Convert

A verified chat or vision-language model offers **Serve**. Choosing it opens Run with that model selected and leaves the conversion record unchanged. Non-servable task types do not offer Serve.
