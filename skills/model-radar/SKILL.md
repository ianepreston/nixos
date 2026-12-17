---
name: model-radar
description: Review local-LLM leaderboard leads and publish human-approved candidate evaluation issues.
---

# Model radar

Run `task llm:radar` first. It collects the agreed public leaderboard sources
(LiveBench, Aider Polyglot, SWE-bench Verified, BFCL, OCRBench v2 and
olmOCR-Bench), Hugging Face's trending new releases, and the current fleet
evaluation targets. Its first report classifies incomplete leads as pending;
it creates no issue and downloads no model.

Review the lead report at `${XDG_CACHE_HOME:-$HOME/.cache}/nixos-llm-radar/leads.json`.
Community posts can supply context, but they are leads only. Do not promote one
until it has all of:

- a primary Hugging Face model repository;
- one exact GGUF artifact (or a complete shard set) in a Hugging Face
  repository;
- the source URL and published score that make it worth considering; and
- `config.json` content sufficient for the radar's KV calculation.

The collector uses these publisher sources and scores:

- LiveBench: the site's default release CSV and category definitions, with the
  site's category-weighted global average (`generalist`).
- Aider Polyglot: the published percent-correct table (`coding`).
- SWE-bench Verified: the official leaderboard JSON, resolved percentage for
  open-model submissions (`coding`). The score includes the named agent and
  its harness; multi-model submissions are excluded.
- BFCL v4: the leaderboard's overall accuracy CSV (`generalist`); prompting and
  function-calling variants may differ.
- OCRBench v2: the publisher's English-subset average CSV (`vision`); this is
  not the Chinese-subset score.
- olmOCR-Bench: AllenAI's benchmark table and overall score (`vision`). These
  are document-processing system results; the olmOCR row identifies a pipeline
  release, not necessarily a unique model revision.
- Hugging Face new releases (`hf-releases`): the trending GGUF,
  `text-generation` and `image-text-to-text` listings, collapsed to original
  releases (below). Unscored, so it catches a family no leaderboard lists yet.

The collector reviews every scored row against the tracked shortlist policy
in `scripts/llm-radar-policy.json` and the exported fleet targets, and
records a status and reason for each. After deduplicating family/template
variants (`variant`) and dropping names that match no open-weight family
token (`not-open-weight`), a row is shortlisted only if, for at least one
alias of its role on some host, it:

- beats that alias's incumbent on the same source by the source's
  `minImprovement` (`incumbent-suppressed` otherwise). Where the policy
  records the incumbent's absence from a source, it must instead reach the
  source's `scoreFloor` (`below-threshold` otherwise);
- is not known to exceed the host's review-size envelope
  (`outside-envelope`). Size comes from cited policy entries or the row's
  name. An unknown size is shortlisted with a note to confirm the primary
  repository, never treated as too large.

`hf-releases` leads have no score, so no comparator or threshold applies.
Each trending repo is followed through its `base_model:quantized:` tags (up
to four hops) to an original release, so every quant and re-quant of one
model is one lead, ranked by its best-trending repo. A root is then excluded
as:

- `derivative`: a finetune, merge or adapter of another author's model. A
  finetune of the same HF author's own base is that vendor's post-training
  and stays original (a lineage rule, not an organisation list: NVIDIA's
  Nemotron-3.5-Bolt is tagged a finetune of Google's Gemma, so it is a
  derivative here);
- `not-chat`: a `pipeline_tag` other than `text-generation` (`generalist` and
  `coding`) or `image-text-to-text` (`vision` and `generalist`);
- `stale`: created more than the policy's `maxAgeDays` (180) ago;
- `already-filed`: an open or closed `llm-candidate` issue body names the
  root's repo id, so `collect` reads the GitHub ledger too;
- `unresolved`: a lineage or root lookup failed.

A vendor's `-GGUF` repo and its safetensors repo are one family (`variant`).
Size comes from the root's `safetensors.total` (or a GGUF-only repo's
`gguf.total`), basis `hf`, ahead of policy entries or the name, and the
envelope still applies. The first five by trending order are shortlisted as
an "unscored release lead" with `primaryRepo` already filled in. That means
the model card is worth reading, not that it beats anything: promotion still
needs the exact GGUF artifact and, for a fair comparison, a score source.

Rows the policy cites as API-only are `no-public-weights`. The best five
eligible rows per source are shortlisted; the rest are `over-cap`. Each
shortlisted row lists the host/alias pairs it `challenges`. A row's per-alias
verdicts carry the comparator score or the recorded reason it has none.

These are leads, not proof that a model is open or runnable: verify the
exact weights, revision, availability, and benchmark setup before promotion.
The envelope is a review screen, not a fit claim. `unavailable` means a fetch
failed; `unsupported` means the source format or scored rows changed;
`no-shortlist` means it parsed but no row passed the filters above. These
states and reasons appear in both local reports.

When an alias's incumbent changes, update its comparator entry in the policy:
the `llm-radar` flake check fails until every alias has a comparator or a
recorded absence for each source of its role. Until then, a stale comparator
falls back to the source floor rather than suppressing leads.

Place the reviewed records in a local, disposable JSON file. Its top level is
an array; each record uses this shape:

```json
{
  "family": "Example-7B-Instruct",
  "revision": "v1.2",
  "roles": ["coding"],
  "modalities": ["text"],
  "sourceUrl": "https://example.invalid/leaderboard",
  "publishedScores": {"LiveBench": 42.0},
  "primaryRepo": "org/example",
  "artifactRepo": "org/example-GGUF",
  "artifactFiles": ["example-q4_k_m.gguf"]
}
```

Run `task llm:radar CANDIDATES=/absolute/path/to/candidates.json`. The script
fetches the primary `config.json` and exact declared GGUF/shard sizes itself,
then does the reproducible policy work: target/runtime fingerprints, GitHub
deduplication across open and closed `llm-candidate` issues, and the fit
classification below. It reads the language model's dimensions from a
multimodal repo's nested `text_config`/`llm_config`. The role list restricts a
coding lead to the `code` alias rather than drafting an irrelevant generalist
comparison. It writes drafts only.

The fit classification, all with an explicit 1-GiB compute-buffer reserve:

- MoE (any positive expert count) is `manual-review`: residency depends on an
  offload plan.
- Dense weights that cannot be resident on their own are `reject`; no
  attention design shrinks weights.
- Active sliding-window, hybrid linear/recurrent, latent (MLA) and any
  `model_type` outside the script's standard-attention set are
  `manual-review`. Qwen-style `sliding_window: null` is plain attention.
- Otherwise the standard KV estimate decides `draft` or `reject`.

Read every draft. In particular, `manual-review` means the configuration is
not enough to claim it fits; it is a retained candidate, not an approval.
Reject missing/ambiguous artifact evidence instead of guessing a quant or
shard set. To confirm a replay makes no duplicate without publishing, save
`gh issue list --label llm-candidate --state all --json number,body`, append
the drafts' bodies, and re-run the same inputs with
`python3 scripts/llm-radar.py radar --target ... --candidates ... --ledger <file>`.
The drafts move to `duplicates`.

For a human-approved draft, create exactly one issue labelled `llm-candidate`
with the rendered title/body. Take host and engine facts from the published
inference contract, never from an engine's own options: the targets
`task llm:radar` exported from each host's `myInference.published`, and
`scripts/llm-host-attr.sh <host> engine` for the engine (`llama-cpp` or
`basalt`) serving a target host. Do not add a model to that engine's model
list, download weights (a GGUF or a Basalt pack), or run an eval; serving and
evaluating belong to the `llm-eval` skill. A candidate for a Basalt host is
still identified by its GGUF, which the fit arithmetic sizes; `llm-eval`
checks whether a Basalt pack exists for it. Record its final
accepted/deferred/rejected reason in that issue; GitHub is the durable
ledger. The local cache and candidate JSON are disposable.
