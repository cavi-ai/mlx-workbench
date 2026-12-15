# Your first model

Choose **Quick chat** in the first setup step to [send a message](../workflows/use.md) before installing Python. When Apple’s on-device model is ready on macOS 26 or later, **On device** opens with the message field ready. Write a question or choose **Use example**, then press **Send**. You don’t need to start a server or download a model in Workbench.

If **Local server** opens instead, select **On device** to check availability or use an existing OpenAI-compatible server that accepts requests without a key. Close Quick chat to resume setup.

This walkthrough takes one model from Hugging Face Hub to a verified loopback endpoint that your coding tools use. It assumes [Installation](installation.md) is done.

## 1. Check Settings

Open **Settings** and confirm:

- **Engine → mlx-agent checkout** points at a checkout containing `scripts/mlx-agent`, and the engine status is ready. If the runtime needs setup, **Open Health** shows the fix.
- **Model locations** lists your GGUF roots and MLX roots. With none configured, the app discovers common folders such as the Hugging Face cache, `~/.lmstudio/models` and LM Studio's configured downloads folder.
- **Storage** sets the output directory for converted models and the quarantine directory.

## 2. Look at what you have

In setup, **Use these roots** waits for the chosen folders to be saved and read back. If saving fails, use **Retry** or **Skip these folders**. The scan uses the saved folders.

After **Scan my library**, Library suggests one next step. Open an eligible running model in **Use**, review an unchecked file, repair a missing runtime or visit **Model sources**. A failed or partial scan offers another scan. You can dismiss the suggestion. It starts no model, download or installation.

**Library** lists every model under your roots with its quantization, size, readiness and whether it fits in memory now (**Fits**, **Tight** or **Won't fit**). Select a model for its details and lineage. If a model you want is already here, skip to step 4.

## 3. Add a model from Hugging Face

Press ⇧⌘V with a Hugging Face model link on the clipboard, or paste it into Convert. The intake window shows a verdict before anything downloads:

- **Convertible**: download, then convert in Convert.
- **Convertible after install**: install the needed backend with one click first.
- **Already MLX**: download straight into your output directory.
- **GGUF repository**: pick one quant file to download.

The window also shows the estimated output size, whether it fits on this Mac and whether the model is already in your Library. Confirm the download. See [Add from Hugging Face](../workflows/hugging-face.md) for every verdict.

## 4. Convert and verify

In **Convert**, choose the quantization width. Each tile shows the output size and fit. **Preview conversion** shows the exact command, destination and preview hash. **Confirm conversion** starts the job; a progress ring tracks bytes written and the job log is one click away. **Activity** shows the same job on its timeline.

When the output appears, the conversion quality gate runs. Chat models are served on a temporary loopback port and answer canary prompts; speech, classification and image models run their own canary. A model that passes is marked **verified**. A notification announces the result.

## 5. Serve it

Open **Serving** and choose the verified model. **Save as endpoint** keeps a
stable port and loads weights on the first request. Review its port,
authentication, residency and inference settings, then add the endpoint.
**Start now** offers a temporary server with **Preview serve** and **Confirm and
run**. Model servers bind to loopback.

Select the endpoint to see **Status**, **Load**, **Inference**, **Experimental**,
**Server** and **Tasks** in one form. The bar above the form keeps the base URL with a copy
button, the port, the key lock and **Start server…** in view. Copy the model ID from **Status**,
or choose a client’s setup.
Use **Monitor** for model status, reported token usage and response throughput.
Closing the main window keeps serving; the CPU icon in the menu bar provides
quick access. See [Serving and Monitor](../workflows/run.md).

## 6. Wire a client

Open **Clients** → **Connect app…**, choose your app and running model, then **Review setup** → **Apply setup** → **Test connection**. The review shows the config destination and authentication; **Undo setup** restores the previous settings. See [Clients](../workflows/clients.md).

## Next

- [Compare](../workflows/compare.md) the model against another quantization on your own prompts before settling on it.
- [Disk space](../workflows/reclaim.md) the source weights once the converted model is verified.
- Quit through the app menu. Endpoints keep their own Stop and Unload controls in Serving and the menu bar.
