# Use models

**Use** keeps conversations and model tasks in the workbench. Select a ready
model in Library and choose **Chat** (or **Use** for a task model), or choose **Use…** beside a running
server in Serving. **New** starts another work session with a ready model. Wide windows keep the session history list visible beside the conversation.

## Check a JSON reply

Choose **Check JSON** on a recorded reply. Name up to 32 distinct top-level fields, choose their JSON types and press **Validate reply**. The local check accepts one object up to 1 MiB. It permits additional fields and treats nested objects and arrays as whole values. It reports missing keys, wrong types and invalid JSON. A stopped, interrupted or token-limited answer remains incomplete. Editing the checks clears the result.

The check is optional and local. It does not change generation settings, send another prompt or persist the checks.

## Conversations

Choose a running connection in **Server**, enter a message and choose **Send**
(⌘Return). The message field starts in the center of a new conversation and
moves below the transcript after the first message. Each request includes the
conversation's completed turns. History
is stored locally and reopens without relying on a server response cache.
For models that stream inline reasoning, Chat shows the reasoning separately
and groups incoming chunks into updates as the response arrives.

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

**Request settings** controls the response token limit, temperature and system
instructions. Apply them to the conversation, or save them as defaults for new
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

## Model tasks

Classification, embeddings, speech, music, image, video and 3D models use their
existing task forms and artifact viewers. A vision-language model can also open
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
**Work sessions** opens conversation history separately. Model tasks keep history
beside the work at wide sizes; at smaller sizes, **Work sessions** opens it
separately so the task controls remain visible.
