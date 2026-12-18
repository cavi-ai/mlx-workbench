# Discover

**Discover** offers **Browse candidates** and **Recommend for a task**. Both ask the engine about Hugging Face Hub candidates. Neither downloads weights; downloads go through [Add from Hugging Face](hugging-face.md). Switching modes preserves their current drafts and results without starting either operation.

## Browse candidates

If the catalog cannot be reached, check your connection and choose **Discover** to retry. Open **Details** for the original network message.

**Discover** runs the engine's `discover` command and lists ranked MLX candidates from remote catalog metadata. The first visit after launch loads **Most downloaded**, four per role, without selecting **Discover**.

1. Choose an order: **Most downloaded**, **Trending**, or **Newest** (new uploads from trusted publishers such as mlx-community and lmstudio-community). Changing it searches again.
2. Optionally type a name in **Search Hugging Face** and press Return. The text matches repository names; leave it empty to browse.
3. Optionally pick a **Role**, set the number of candidates per role, or turn on **Fast**. **Any** covers every supported role, so the total can exceed the limit. **Fast** uses repository names instead of inspecting each model; sizes and memory-fit estimates may be missing.
4. **Discover** runs the search with the current settings.

Candidates from every role appear as one list in the chosen order, one row per repository. Repositories that hold only GGUF files are left out. When a live memory reading is available, the first tool-calling chat model that fits this Mac's model budget and is not in the Library leads the list, marked **Recommended for this Mac**.

**Stop discovery** cancels only the current search. Search controls stay busy
until that request exits; **Discover** then starts a fresh search. Previous
successful candidates remain visible while searching, after a failure, or after
stopping, labeled **Showing previous search results** with their original order,
search text, role, limit and inspection mode. Editing the controls does not relabel those results.
A successful search replaces them, including when it finds no candidates.
**Clear** removes the displayed results when no search is running. Results are
kept while switching modes or routes, but are not saved across app launches.

Each candidate shows its license, a fit bar for this Mac and an **In Library** mark when it is already on disk across Hugging Face cache snapshots, Workbench managed downloads, LM Studio folders or scanned repository paths (matched case-insensitively, excluding incomplete or quarantined entries). **Hide models in Library** hides already-owned candidates by default and shows how many were hidden, with **Show all** to reveal them. Selecting any candidate row opens its detail sheet with the full memory-fit breakdown, recommendation rationale, community counts, license, role tags, **Open on Hugging Face** and **Copy repo id**. Owned rows offer **Show in Library** instead of **Add from Hugging Face…**.

Memory fit is an estimate, not a runtime check. **Add from Hugging Face…** opens
a separate review before downloading; use **Recommend for a task** to check
installed candidates through local runtimes.

When cached metadata exists or a catalog provider is configured, a separate **Catalog metadata** section shows it; otherwise Discover omits that panel. Role-based discovery remains available. This cache does not determine which models are installed; Library scans do.

## Recommend for a task

This mode runs the engine's `adopt` flow for one role. It builds a shortlist and checks installed candidates through local runtimes, using generation and role probes where supported. Verification can load a model into RAM. A recommendation's evidence strength shows whether it came from runtime checks, metadata or heuristics; it is not a Workbench conversion verification verdict.

1. Pick the requested **Role**. **Fast** uses heuristic-only discovery enrichment; installed candidates still receive runtime verification prompts. **Offline metadata** uses cached discovery and makes no metadata network requests; local runtime probes still run.
2. **Verify and recommend** starts the checks. **Refresh** reads the recommendation's saved status.

**Stop checks** cancels Workbench's current verification request. Controls stay busy
until its process exits. Saved results are kept and may be partial or still say
`running`; **Refresh** reads that saved state, while **Verify and recommend** starts
a new workflow. A local runtime may finish an in-flight prompt and keep its model
loaded after Workbench stops checking.

The recommendation shows its fit on this Mac and a next step: **Run…** for a model you have, or **Add from Hugging Face…** for one you do not. Each request keeps its own state file, and a failed refresh keeps the last known result, labeled **Last known state**. Existing saved Adopt navigation opens this mode in Discover.
