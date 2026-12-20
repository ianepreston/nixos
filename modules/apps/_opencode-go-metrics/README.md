# opencode-go-metrics data files

`collector.py` reads the usage windows, prices and per-model limits from
the OpenCode Go API on every run. Only capability data has no API, so it
is kept here by hand. The module header in
[`../opencode-go-metrics.nix`](../opencode-go-metrics.nix) covers the
collector, the metrics and the alerts.

| File | Holds | Keyed by |
| --- | --- | --- |
| `capability.json` | each model's tier, plus benchmark scores recorded under the names their source publishes | `/v1/models` `id` |
| `aliases.json` | for each model, its name in each score source | `/v1/models` `id` |

## When to refresh

`journalctl -u opencode-go-metrics` warns on each run about:

- a model `/v1/models` lists that `capability.json` lacks;
- an `aliases.json` name that its score source has no entry for;
- an `aliases.json` model that `capability.json` lacks.

`opencode_go_model_available 0` marks a `capability.json` model that Go no
longer serves; delete its entry, and its alias if it has one.

Per-model limits and prices are not kept here. Go reports them in
`/v1/models` (`go.monthly_usage.go`, `cost`), and that includes temporary
raises shown on the console's limits page.

## `capability.json`

Every model `/v1/models` lists needs an entry in `models`, even when it has
no tier:

```json
"glm-5.4": { "tier": "frontier", "basis": "databricks-ai-index" },
"kimi-k3": { "tier": "strong", "basis": "judgment" },
"jev-1.16": { "tier": null, "note": "decision model, not chat" }
```

- `tier` is one of `fast`, `workhorse`, `strong` or `frontier`, published
  as 1–4 on `opencode_go_model_capability_tier`. Use `null` for models with
  no place on a chat-capability scale (embedding, decision, and free
  contributor models that have no Go limit), with a `note` saying why.
- `basis` says where the tier came from:
  - `databricks-ai-index`: the model's score in `scores` falls in the
    `bands` at the top of the file (quality of at least 92 is `frontier`,
    88 `strong`, 84 `workhorse`, anything lower `fast`).
  - `judgment`: no score exists for the model. Place it by its position
    in its family (flash below pro/max, a newer generation above an older
    one) and by any score for a sibling model, and say which in `note`.
    Move it to the score's band when one is published.

`scores.<source>.models` copies a source's numbers verbatim under that
source's own model names. Each becomes an
`opencode_go_model_capability_score{source, metric}` series once
`aliases.json` maps a Go model to that name.

### Refreshing the Databricks AI Index scores

The index (<https://developers.databricks.com/ai-index>) embeds its
"Cost per Task vs Quality" data in the page as Next.js flight data. Fetch
the page, decode the `self.__next_f.push` chunks, and find the `models`
array after `"title":"Cost per Task vs Quality"`. Each entry has `name`,
`quality` and `cost` (dollars per task). Copy the ones that match a Go
model into `scores.databricks-ai-index.models` as `quality` and
`cost_per_task_dollars`, and set `as_of` to the page's "Benchmark run"
date. Then re-band the `databricks-ai-index` tiers and map any new names
in `aliases.json`.

A score for a different snapshot of the same model (for example a dated
release before the one Go serves) can stand in, with a `note` naming the
snapshot. A different version number cannot.

## Running the collector by hand

The collector reads the key from `OPENCODE_API_KEY_FILE`, falling back to
`OPENCODE_API_KEY`. On a workstation the key is at the sops path
`modules/programs/vibes.nix` declares. Run this from this directory:

```sh
TEXTFILE_OUT=/tmp/opencode-go.prom CAPABILITY_FILE=capability.json ALIASES_FILE=aliases.json OPENCODE_API_KEY_FILE=~/.config/sops-nix/secrets/opencode-go-api-key nix shell nixpkgs#python3 -c python3 collector.py
```
