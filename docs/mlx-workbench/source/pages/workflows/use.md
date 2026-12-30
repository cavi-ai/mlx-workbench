# Use models

**Use** keeps conversations and model tasks in the workbench. Select a ready
model in Library and choose **Chat** (or **Use** for a task model), or choose **Use…** beside a running
server in Serving. **New** starts another work session with a ready model, while the model switcher menu (**Switch model…** when an endpoint is stopped, or clicking the active model title) switches an empty session's model in place without discarding your draft. Before your first session, search ready models by name or path and select one. Press Return to open a single match. Once you have saved sessions, wide windows keep history beside the conversation.

## Quick chat

Choose **Quick chat** in the setup assistant or in **Use**. Each **Send**
(⌘Return) starts a separate exchange with an 8 KiB message limit and a
512-token reply limit. Switching destinations keeps each draft separate and
clears the reply. Closing the sheet clears both drafts. Quick chat saves
no history and installs no runtime. Use a work session for conversations,
files or authenticated Workbench servers.

### On device

On macOS 26 or later, Quick chat opens here when Apple Intelligence is
enabled and the system model is ready. Type a message or choose **Use example**
to fill in an editable question. Only **Send** asks Apple’s on-device model
for a reply. No engine, Python installation or server is required. **Stop**
discards the partial reply. If availability changes, **Check again** checks
readiness without sending your message. **Use local server** opens the server
form with its own draft. Workbench never redirects an on-device message.

### Local server

If the system model is unavailable, Quick chat opens here. Choose **On device**
to see why. To use a server, enter the loopback URL of a trusted
OpenAI-compatible server already running on this Mac. The server may load a
model or forward the message. Quick chat accepts no credentials.

Select **Check models**, choose a model and write a message. **Send** checks
the model list again before sending. **Stop waiting** closes the request.
The server may continue working.

## Request structured output

Enable **Require a JSON object** under **Local server** in Quick chat or in **Request settings**
for a conversation. Enter one required field per line. For example, use
`name: string` on one line and `count: integer` on the next. Use up to
32 distinct names and the types `string`, `integer`, `number` and `boolean`.

Workbench requests a strict JSON schema with no additional fields. The
server must support the OpenAI `response_format` parameter. Workbench
checks the finished answer locally as well. A rejected request or a
mismatched answer never triggers a retry without the schema. Failed answers
stay out of later conversation context.

## Check a JSON reply

Choose **Check JSON** on a recorded reply. Name up to 32 distinct top-level fields, choose their JSON types and press **Validate reply**. The local check accepts one object up to 1 MiB. It permits additional fields and treats nested objects and arrays as whole values. It reports missing keys, wrong types and invalid JSON. A stopped, interrupted or token-limited answer remains incomplete. Editing the checks clears the result.

The check is optional and local. It does not change generation settings, send another prompt or persist the checks.

## Ask about a text file or PDF

Open a chat with a selected server. Choose **Text or PDF** and select a regular
UTF-8 text or Markdown file up to 256 KiB, or an unlocked PDF that allows text
copying. PDFs can contain up to 100 pages and 16 MiB of file data. Workbench
extracts up to 256 KiB of selectable text locally. Images and pages without
text are omitted. Check the reading order and page range in the preview.
Only selected text is sent. The digest covers the entire original file.

Choose the first and last lines.
Review the destination and the exact text, including its filename and line
numbers. A selection can contain up to 8 KiB. **Attach excerpt** saves a copy
of the selection and its original location with the local draft. You can
expand it to see the byte range and file digest, reveal the original in
Finder, replace it or detach it before sending. No folders are indexed.

**Send** includes the reviewed text with this question. The combined message
must fit within 32 KiB. Later questions omit the attachment. The earlier
question and answer still appear in conversation context and can include
quoted material. Workbench checks the whole file and destination again before
sending or retrying. If either changed, select the text again for a new
message. If the file is missing, the saved excerpt remains readable offline.
A matching source confirms the selected bytes. Check the answer against the
passage yourself.

Markdown and JSON conversation exports include the selected text and
filename, including an unsent attachment. Both omit the original source
directory. Review the contents before sharing.

## Conversations

Choose a running connection in **Server**, enter a message and choose **Send**
(⌘Return). The message field starts in the center of a new conversation and
moves below the transcript after the first message. Each request includes the
conversation's completed turns. History
is stored locally and reopens without relying on a server response cache.
For models that stream inline reasoning, Chat shows the reasoning separately
and groups incoming chunks into updates as the response arrives.
If MLX-LM wraps an answer in the closing marker for disabled reasoning and
the end-of-turn token, Chat omits both markers from the completed answer.

A new conversation is titled with the model name. The first message replaces
that title with the question. Opening an older conversation replaces a stored
snapshot id with the model's current Library name. A conversation that already
has a title and turns keeps that title.

If no server is available, the conversation shows the model's name and says it
is not running. **Send** stays unavailable and the draft is kept. Choose
**Start & Chat** beside the draft to start a verified saved endpoint directly (or choose **Start server…** to review or select a role).
If the model has no endpoint, it asks which
chat role to use, listing each role that accepts the model with its port. A free role reviews a new
server on that port; a taken role names the model it replaces and reviews moving
that endpoint to this model. A new server loads on the first message and
releases the weights afterward. If there is a saved endpoint for the model, the
review uses its existing settings. An unverified model asks you to confirm that
explicitly. If startup fails, the review shows the reason and retains your draft.
**More settings…** opens Run for the port, role and inference controls, then
**Return to Use**. A single matching running server is selected after it starts;
choose a connection when several match. Opening a conversation does not start a
server or download weights. **Manage server…** opens Run for a server that is
already selected.

The server's inference API key is read from Workbench's credential store.
A missing key or changed server refuses the request and retains the draft.
A replacement process on the same port is a different connection; select it
explicitly before continuing. Every recorded reply keeps its original server
identity and request settings.
Use the refresh control beside Server to read the current connections. The list
also refreshes when opening Use and after a request, without changing the selected connection.

**Request settings** sits beside the conversation on wider windows and opens
from the conversation toolbar on narrower windows. Unapplied edits follow the
conversation between layouts. Apply the response limit, temperature, advanced
sampling and system instructions to the conversation, or save them as defaults for new
conversations. The server retains its own inference settings and memory policy.
These controls do not change a running server's configuration.

Vision servers offer **Image** for PNG and JPEG inputs. Images are verified and
kept in the app's input folder, with one copy per content digest. Follow-up
messages can reuse them after the original file moves. Each image is at most
8 MB; a conversation request can include at most 8 MB of image bytes across its
current context. Up to four images can accompany one message. Text-only servers
do not offer image input.

## Stop, recover and export

**Stop waiting** (⌘.) closes only the conversation's owned request. The server
may still be finishing inference; Workbench does not report server cancellation
without confirmation. Partial text remains available. **Try again** is an
explicit new request and preserves any new unsent draft.

Interrupted replies reopen as interrupted. Reopening history never resubmits
inference. Workbench saves a pending turn before sending it and checkpoints
streamed text. Quitting flushes the latest draft; a save failure offers keeping
the app open or quitting without saving.

Use the export menu for Markdown or JSON. Exports include conversation text,
reply states, server identity and image metadata; image files remain in the
app's input folder. Export can recover a draft even when history cannot be saved.
A save error offers **Save again** and keeps unsaved text visible.

Conversations support 100 turns and 8 MB of recorded text, with prompts of up to
32 KB. When a limit is reached, export the work and start a new conversation.
Partial or interrupted replies are not silently added to the next request's
conversation context. Replies do not establish verification or comparison results.

## Reuse a task recipe

Open a successful classification or music result. Use **Check a decision and
copy recipe** to compare a named choice with an expected label. For a music
result, play the WAV and use **Listening review and recipe** to rate how well
it matches its description from 1 to 5. Choose **Save review**. A saved score
describes that recording alone. On reopening, expand the review to check the
task, input and output again. **Recheck saved review** repeats those checks.

Expand **Recipe inputs** and inspect the JSON. **Copy recipe JSON** includes
the task inputs, such as text, instructions, caption or lyrics, and any
expected label. It omits the model path, task ID, output and listening score.
Only copy content you can share with the destination. The Workbench recipe
supports up to 64 KiB of JSON and requires a complete music request or a
classification request with a named choice.

In a matching task form, choose **Review copied recipe…**, check the inputs
and model, and choose **Replace draft**. Starting the task remains a separate
action. During this session a new result with identical classification inputs
can use the imported expectation. Saved reviews take precedence. Other task
types and incomplete evidence cannot produce a recipe verdict.

## Model tasks

Classification, embeddings, speech, music, source separation, image segmentation,
image, video and 3D models use their task forms and artifact viewers. ACE-Step
models offer cover, repaint, musical structure, reference audio and tuning.
Repaint requires a start and end time. ACE-Step base checkpoints can also add
tracks with Complete. Source separation accepts WAV, FLAC and MP3, and SAM-Audio
uses a sound prompt with optional time anchors. LTX-2.3 video models can use an
image and audio. Image segmentation takes a bounding box or point prompts. A vision-language model can also open
**New model task** from the New menu. **Run on** selects a running typed endpoint
or a one-off run. The selected source is retained with the work session.

Jobs and artifacts remain in their engine-owned store. After restart, select a
recorded job to inspect, play or export its verified output. A missing model does
not remove recorded results. [Local inference tasks](library.md#local-inference-tasks)
describes cancellation, input reuse and unconfirmed-submission recovery.
The window toolbar's **Activity** button follows an active one-off run when
you switch conversations or leave Use.

When checking media reuse support across multiple models, capability queries run
concurrently with bounded parallelism; a failure for one model records its error
without clearing reuse capabilities already confirmed for other models. Lab
workspace refreshes fetch workspace snapshots and study lists concurrently while
preserving workspace revision guards, and study recipe capture validates against
any model advertised by the engine's recipe catalog.

In wide conversations, model and connection controls appear beside the transcript.
The **Sessions** rail keeps conversation history at the leading edge; drag its
edge to resize it.
**Work sessions** opens conversation history separately. Model tasks keep history
beside the work at wide sizes; at smaller sizes, **Work sessions** opens it
separately so the task controls remain visible.
