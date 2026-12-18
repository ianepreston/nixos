# llama.cpp inference
Runs llama.cpp's `llama-server` (OpenAI-compatible HTTP API) on a host
with an NVIDIA GPU. Thin wrapper over nixpkgs' `services.llama-cpp`
that adds this flake's cross-cutting concerns: a CUDA build scoped to
the host's GPU, a sops-fed API key, and a source-scoped firewall hole
for hosts that serve other machines on the LAN.

Deliberately daemon-only. The HTTPS/authentik front door is *not* part
of this module: a server's LLM gateway (`modules/apps/llm-gateway.nix`)
generates it from the published contract for every backend it fronts,
this host's own included. terra runs Basalt instead
(`modules/system/basalt.nix`, #1232), fronted the same way. The module
does own the model cache's `myAppState` entry (preserve-only, guarded so a
host without the server profile's `myAppState` still evaluates).

The module is the llama.cpp adapter of the
[inference contract](../_inference/README.md): consumers read
`myInference.published`, and those on other hosts its
[fleet view](../_inference/README.md#the-fleet-view), never `myLlamaCpp.*`.

## Router mode (#519)

llama-server runs as a **router**: the main process holds no model and
instead spawns one child llama-server per model on a loopback ephemeral
port, routing each request by the `"model"` field in the body (or the
`?model=` query param on GET). That is what lets a host serve more than
one model without a config edit and a rebuild — which matters because
there is no single best model per host (see #517/#518/#524: vision and
generalist capability do not fit in one GGUF that fits these cards).

The operator-facing contract (the mandatory, exact `model` field, `aliases` as
the stable name to point clients at, swap-on-demand and its measured cost)
is owned by the runbook's
[Router mode](../../../docs/runbooks/local-llm.md#router-mode-one-model-at-a-time) section. What follows is
the mechanism behind it that explains odd wiring in this module.

**The cache is a model source, not just storage.** The router always
enumerates `LLAMA_CACHE` in addition to the preset, deriving a name of
`<repo>:<TAG>` per cached GGUF, so keeping the cache pruned is a
correctness concern (the
[runbook](../../../docs/runbooks/local-llm.md#model-files-are-not-nixs-problem) owns the prune
procedure).

A cached name's `<TAG>` is derived from the *filename*, not from
whatever `-hf` asked for: `get_gguf_split_info(path).tag`, the last
`[-.]([A-Za-z0-9_]+)` run in the name. For a quant whose tag carries a
prefix the filename keeps but the derivation drops (unsloth's `UD-`
dynamic quants are the fleet's case), the two spellings differ, and the
preset entry itself is renamed to the derived one: a model configured as
`<repo>:UD-IQ3_XXS` is listed once, as `<repo>:IQ3_XXS` with
`source: "preset"` and its alias, and no `UD-` entry exists (#1199). The
configured name survives only as the `--hf-repo` value in that entry's
`status.args`, and the router answers 400 to a request by it. Clients use
aliases, so serving is unaffected. Tooling that matches a configured name
against `/v1/models` goes by id, alias or `--hf-repo`, and then addresses
the entry by its id (#1221): the eval harness through
`scripts/llm_router.py`, the prune guard in jq. Don't drop `UD-` from the
configured name to make the two agree: `-hf` with the bare tag asks
Hugging Face for a quant the repo doesn't publish under that name.
Nothing configures the cache scan away (`load_from_cache` is
unconditional), so treat an unaliased entry in `/v1/models` as
suspect, check it against the cache listing (`task llm:models`) before
assuming it is prunable garbage, and don't point a client at one.

**Router CLI flags outrank the preset.** llama.cpp merges the router's
own argv into every child's preset at *highest* precedence, so a `-c` on
the router would silently override every model's `ctxSize`. Anything
model-shaped must live in `models.<name>`; only genuinely service-wide
flags belong in `extraFlags`.

`--models-max` is pinned to 1 rather than exposed as an option: on the
Linux hosts that run this, no two configured models fit in VRAM at once
(see #524), so this is deliberately swap-on-demand, not concurrent serving.
The measured costs are in the runbook. Swapping is not uniformly cheap,
though: a model with `nCpuMoeLayers` set also has to stream its offloaded
expert weights back into host RAM, which makes it the slow one to bring
up.

## Model files and the CUDA build

Both are operator procedures and live in the runbook: how GGUFs are fetched
into `LLAMA_CACHE` and pruned
([Model files](../../../docs/runbooks/local-llm.md#model-files-are-not-nixs-problem)), why
the cache sits in the state directory rather than `/var/cache`, and why the
CUDA build is local and pinned to one architecture
([The CUDA build](../../../docs/runbooks/local-llm.md#the-cuda-build-is-local-and-unavoidable)).
One fact belongs here because it was verified against the pinned build: a
vision model's mmproj needs no declaration and does not leak across models in
the same router (at b9190 a text-only model in the same preset reported
`input_modalities: ["text"]` while the vision model reported
`["text","image"]`). The flip side: `-hf` loads a repo's mmproj whenever one
is published, so a natively multimodal model served for text still pays its
VRAM (888 MiB for a 27B model's BF16 projector, enough to fail a load,
#1199). `models.<name>.mmproj = false` renders `no-mmproj` for that
model.

## Evaluation (#555)

Model selection is decided per **alias** on one host: a candidate is
challenger-vs-incumbent for `text`, `vision` or `code`, never "is this
model good". Two pieces feed that:

**`myLlamaCpp.evaluation`** declares what eval tooling needs: the host's
resident VRAM budget, plus each alias's role and modalities. `operator.nix`
fills in the active context, KV-cache types and MoE offload from
`models.<name>` and publishes the result as
`myInference.published.evalTargets`, the engine-neutral
[inference contract](../_inference/README.md) that `task llm:radar` (the
`model-radar` skill) and `task llm:gate` read. Eval code reads that export and
never the router's private preset. The target type, the export skeleton and
the alias checks are shared with Basalt through `../_inference/common.nix`;
this adapter adds only llama.cpp's sizing fields.

The radar's shortlist policy (`scripts/llm-radar-policy.json`: per-source
thresholds, the review-size envelope, cited family sizes, and each alias's
incumbent comparator), sizing and issue deduplication have offline unit
tests (`scripts/llm-radar-test.py`), run by CI and `task check` as the
`llm-radar` flake check: `nix build .#checks.<system>.llm-radar`. That check
also receives every inference host's real `evalTargets`, so changing an
alias's incumbent fails it until the comparator entry is updated.

**Fixtures live in the private sibling checkout `../nix-eval-fixtures`**
(`ianepreston/nix-eval-fixtures`). Like `../nix-secrets` it sits next to
this repo, but unlike it it is *not* a flake input: the harness reads it
at runtime, so adding a fixture needs no `flake.lock` bump or rebuild,
and the harness skips the fixture tiers when the checkout is absent.
Its README is authoritative for layout, `meta.toml`, and capture.

The privacy rule for fixture material is stricter than this repo's PII rule,
because a published fixture also stops working as an eval once it is in a
training corpus. The
[`llm-eval` skill](../../../skills/llm-eval/SKILL.md#the-privacy-rule-in-one-place)
owns that rule and its two mechanical guards.

Fixtures are organised per *app feature*, one directory per LLM call
an app actually makes (`tandoor-image-import`, `paperless-classify`,
`paperless-ocr`, …), and each case replays the app's real
`/v1/chat/completions` body. That's because the app's own system
prompt, JSON schema and tool list affect the result as much as the
model does. Bodies are captured with a packet capture on amos1, where the
production apps run: every hop to an inference server is plain HTTP
(amos1's loopback `:8091`, terra's Basalt on LAN `:8080`), whether it goes
through Caddy or, like paperless, straight to terra.

Tier 2 (#613) uses the same checkout differently. Its `coding/` tasks are
changes this repo has already merged: a seed commit, an issue-style prompt and
a hidden grader. A harness the fleet ships attempts each task against the
router by alias (`scripts/llm-agent-eval.py`), so a challenger needs only a
`myLlamaCpp.models` entry (`myBasalt.models` on a Basalt host) and one
`task llm:agent-eval` invocation. It
measures whether a model can do this repo's own work through an agent loop,
which tier 1 replay can't. The harness is pi by default; `AGENT=opencode`
(#1189) runs the same tasks through opencode, so two runs side by side answer
which harness turns a given model into better patches. Model verdicts stay on
pi. The private README covers the task layout and how
to add one.

The agent runs inside a coding-sandbox VM (#1190) and reaches the router
through its caddy route with `llama-cpp/sandbox_api_key`, the second key
llama-server accepts beside the operator's (`nixos.nix`), delivered by the
sandbox's `llm` session secret. Model resolution, seeding and grading stay on
the operator side with the primary key. Rotating the sandbox key revokes every
sandbox's access, eval runs included, without touching the fleet's clients.

Tier 3 (#614) covers what has neither a key nor a grader: Home Assistant
conversation quality, paperless summaries and tag suggestions, and how well
output keeps to a schema. A person judges it, not an LLM. The runner
(`scripts/llm-pairwise-eval.py`) sends the same synthetic prompts from
`pairwise/` to the challenger and the incumbent and stores the responses
under neutral names. The response-to-model mapping goes in a separate file.
The reviewer sees every pair twice, with the positions swapped, and picks A,
B or tie for each check of the category's versioned rubric. A check counts
for a model only when both showings pick it. Any disagreement is a tie, which
cancels position bias instead of letting it pick a winner. The mapping stays
hidden until every presentation has a decision. Changing a rubric or a
prompt invalidates the runs made with it. There is deliberately no
LLM judge, local or API, and so no judge credential. That can be revisited
as an experiment once there's a human-reviewed set to compare one against.
Anything with a key or a grader belongs in tier 1 or 2, not here.

### Running it

The task reference (`task llm:gate`, `llm:eval`, `llm:eval:compare`,
`llm:eval:audit`, `llm:agent-eval`, `llm:pairwise`) is in the runbook's
[Evaluating a model](../../../docs/runbooks/local-llm.md#evaluating-a-model) section, and the
end-to-end candidate procedure (serve a temporary peer, gate, replay,
verdict, adopt or drop) is the
[`llm-eval` skill](../../../skills/llm-eval/SKILL.md).
