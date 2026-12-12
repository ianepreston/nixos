# Local LLM Inference

Two engines serve the fleet. `modules/system/llama-cpp.nix` (llama.cpp) runs on
amos1 and the Apple Silicon `work` host, with a common typed model schema and
preset renderer under `_llama-cpp/`; NixOS uses CUDA/systemd, Apple Silicon
uses Metal/launchd. terra runs [Basalt](#terra-basalt) instead
(`modules/system/basalt.nix`, #1232). Both publish the same operator contract
(`myLlamaCpp.operator` / `myBasalt.operator`: platform, cache, API URL,
credential path and configured model names) and `evalTargets`, and operator
tasks read whichever a host enables through `scripts/llm-host-attr.sh`, never
private service settings.

## Apple Silicon (`work`)

The logged-in primary user's launchd agent serves **http://127.0.0.1:8080/v1**.
`myLlamaCpp.port` is configurable; check availability with
`lsof -nP -iTCP:8080 -sTCP:LISTEN` before changing/activating it. The bind is
restricted to `127.0.0.1`, the bundled web UI is disabled (`--no-webui`), and
there is no proxy, TLS, SSO or LAN listener.

Initially `code` and `text` both select **gpt-oss-20b MXFP4**, at **32768**
tokens with f16 KV cache, all layers on Metal and no CPU expert offload.
Aliases, context and cache types come from `modules/hosts/work.nix` once;
the preset and local pi provider are generated from that declaration. Only one
model is resident at a time, and it sleeps after 600 idle seconds. A first
request downloads uncached weights; activation itself downloads no models.
The 48 GB unified memory is shared with macOS and applications. Start at 32k;
measure memory pressure and real client behavior before raising it. Linux
throughput measurements below do not predict Mac performance.

Validated on the M4 Pro with Chrome, Safari, Slack, Teams and Obsidian running:
pi 0.80.3 completed a streamed request and a `read` tool-call/result round trip.
A synthetic 4989-token prompt with 128 generated tokens measured **662 tok/s
prefill and 58 tok/s generation**, with normal macOS memory pressure and zero
swap. Logs confirm **25/25 layers on Metal** and a 32768-token slot context.
These are one throughput sample, not a coding-quality comparison. A temporary
5-second idle setting released GPU allocations and woke successfully; the
configured timeout remains 600 seconds. A temporary small second model also
verified eviction in both directions under the one-resident-model limit.

Data survives rebuilds, agent restarts and Nix GC under
`~/Library/Application Support/llama-cpp/` (`myLlamaCpp.dataDirectory`):

- `models/`: downloaded GGUFs, outside the Nix store (about 12 GB for the initial model).
- `api-key`: a separate local credential, generated on first launch with mode
  `0600`, read into the server environment at runtime. It never appears in the
  plist, server argv, or Nix store. Clients read the same file. Missing keys are
  generated; malformed/insecure existing files cause startup to fail.

Activate after reviewing the build with `task build_darwin:work`. Inspect and
control the agent as the primary user in their GUI login session:

```sh
launchctl print "gui/$(id -u)/org.nixos.llama-cpp"
launchctl bootout "gui/$(id -u)" "$HOME/Library/LaunchAgents/org.nixos.llama-cpp.plist"
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/org.nixos.llama-cpp.plist"
tail -f "$HOME/Library/Logs/llama-cpp/server.log"

task llm:models HOST=work                 # local status and cache listing; no SSH
task llm:models:fetch HOST=work           # explicit sequential download/load, one token per model
task llm:models:prune HOST=work           # dry run
task llm:models:prune HOST=work APPLY=true
```

Prune uses the same algorithm as Linux, with pinned GNU tools on Darwin. Its
keep-set includes **every configured model**, including idle ones. It refuses
to delete when the router is unreachable, a configured model is absent, or a
candidate path holds a loaded configured model. It never prunes automatically.
`HOST=terra` and `HOST=amos1` retain the existing remote SSH operations.

Home Manager installs pi and combines the local provider with private work
providers in `~/.pi/agent/models.json`. The local contribution consumes the
published `myLlamaCpp.piProvider`; its aliases and limits are generated from
the serving configuration. `settings.json`, authentication state and sessions
remain writable and are not managed.

The same local provider is available as `/etc/llama-cpp/pi-models.json` for
standalone clients. It uses the OpenAI completions API and resolves the key
through `!cat <credential-path>`. To try it with an isolated agent directory:

```sh
mkdir -p "$HOME/.pi/local-llama"
cp /etc/llama-cpp/pi-models.json "$HOME/.pi/local-llama/models.json"
PI_CODING_AGENT_DIR="$HOME/.pi/local-llama" pi --provider local --model code
```

For another OpenAI-compatible harness, set its base URL to
`http://127.0.0.1:8080/v1`, model to `code` (or `text`), context to 32768 and
have it read the local key file at runtime. Compatibility requires checking
streaming and a complete tool-call/result exchange; API resemblance alone is
not a guarantee for every harness. No `vibes` import or fleet sops key is needed.

To roll back, remove the Darwin `llama-cpp` import and `myLlamaCpp` block from
`work.nix`, including its `myPi.providers.local` contribution, then rebuild.
Remove any manually copied provider example separately.
Downloaded weights and the credential remain until explicitly deleted.

## Linux (amos1; terra until #1232)

`llama-server` (llama.cpp's OpenAI-compatible HTTP API) runs on the host with
the GPU, wired up by `modules/system/llama-cpp.nix` — a thin wrapper over
nixpkgs' `services.llama-cpp` that adds a CUDA build, a sops-fed API key, and a
source-scoped firewall hole. A host enables inference with one attr set:

```nix
# modules/hosts/terra.nix before #1232
myLlamaCpp = {
  enable = true;
  cudaCapabilities = [ "12.0" ];      # RTX 5080 / Blackwell / sm_120
  models = {
    "Qwen/Qwen3-VL-8B-Instruct-GGUF:Q4_K_M" = {
      aliases = [ "vision" ];
      ctxSize = 98304;
      cacheTypeK = "q8_0";            # KV cache quantization; f16 is the default
      cacheTypeV = "q8_0";
    };
    "ggml-org/Qwen4-35B-A3B-GGUF:Q4_K_M" = {
      aliases = [ "text" "code" ];
      ctxSize = 131072;
      cacheTypeK = "q8_0";
      cacheTypeV = "q8_0";
      nCpuMoeLayers = 21;             # MoE: 21 of 40 layers' experts in host RAM
      mmproj = false;                 # skip the repo's vision projector
      thinkingLevelMap.medium = "high"; # template has no `medium` effort
    };
  };
  listenAddress = "0.0.0.0";
  allowedClients = [ "192.168.10.11" ]; # amos1 only
  sleepIdleSeconds = 600;
};
```

Two instances run today, and they are not redundant copies of each other:

| | terra (Basalt) | amos1 (llama.cpp) |
| --- | --- | --- |
| GPU | RTX 5080, 16 GB | RTX 3070, 8 GB, shared with Jellyfin |
| `vision` | Gemma 4 26B A4B NVFP4 @ 131072 | Qwen3.5-9B Q4_K_M @ 32768 |
| `text` | Qwen4-35B-A3B NVFP4 @ 131072 | Qwen3.5-9B Q4_K_M @ 32768 (same model) |
| `code` | same model as `text` | — |
| loaded | 10.6 GiB card + 5.4 GiB RAM / ~13.5 GiB card + ~19 GiB pinned RAM | 7186 MiB |
| idle window | 300 s, then the engine exits | 300 s sleep |
| availability | only when the desktop is on | always |
| URL | `llm-terra.<serverDomain>` | `llm.<serverDomain>` |

So `llm.*` is the one to point a client at by default, and `llm-terra.*` is
the larger model of either kind when that machine happens to be up.

## terra: Basalt

terra serves through [Basalt](https://github.com/jesdga95/basalt), a
Blackwell-only engine with its own kernels and NVFP4 experts, since #1232. On
the RTX 5080 it ran Qwen4-35B-A3B at 21.6k tok/s prefill and 274 tok/s
generation on #518's 16,701-token prompt (198 with its drafter off), against
llama.cpp's ~1.7k and 77 with the same model. That is the whole case for a
second engine: it is not a drop-in replacement, and it can't run on amos1
(Basalt builds only for compute capability 12.0 and 12.1).

```nix
# modules/hosts/terra.nix
myBasalt = {
  enable = true;
  cudaCapability = "12.0";
  idleUnloadSeconds = 300;
  models.Qwen4-35B-A3B-NVFP4 = {
    architecture = "qwen4exp";              # -DBASALT_MODELS
    hfRepo = "jesdga/Qwen4-35B-A3B-Basalt";
    revision = "<commit>";                  # pinned download
    sha256 = "<LFS oid>";
    size = 34384266513;
    aliases = [ "text" "code" ];
    maxContext = 131072;
    kv = "int8";
  };
  models.Gemma-4-26B-A4B-it-NVFP4-F8 = { /* … */ aliases = [ "vision" ]; vision = true; };
};
```

What differs from llama.cpp, and why each is wired the way it is:

- **One model at a time, swapped by restarting the engine.** Basalt's router
  answers on the port and starts one engine process per loaded model. A swap
  between `text`/`code` and `vision` costs 4–9 s from the NVMe. `text` and
  `code` are one entry, so switching between them costs nothing: upstream
  takes one alias per entry, and `_basalt/aliases.patch` lets an alias of
  `Qwen4-35B-A3B-NVFP4,text,code` answer to all three. `/v1/models` then lists
  the model's name as `id` and the roles as `aliases`, as llama.cpp does, so
  the eval tooling resolves names the same way.
- **Memory is the price, and idle-unload pays it back.** Qwen4's experts that
  don't fit the card sit in ~19 GB of page-locked RAM while it is loaded, which
  the kernel can't reclaim. A 14 GB `stress-ng` "game" against a loaded engine
  took `MemAvailable` to 768 MiB with 12 s of full-pressure stalls. So the
  engine exits after `idleUnloadSeconds` and takes all of it along: back to
  ~215 MiB RSS and the card at GNOME's 1.4 GiB, and the same proxy then ran
  with no swap and no stalls. `idle-sleep` would free only VRAM and keep the
  RAM, which is the half that matters here. Wait five minutes after an LLM
  session before starting a game; `sudo systemctl restart basalt` frees it at
  once. Nothing loads at boot (`lazy`).
- **The n-gram table stays on the SSD.** Qwen4's 11 GiB n-gram embedding is
  read in 4 KiB rows from the pack (`ple-io direct`, the default). `ple-io ram`
  is faster and locks all 11 GiB, which terra can't spare.
- **Packs are pinned downloads, not a cache.** `basalt-packs.service`
  downloads each configured pack into `/var/lib/basalt/packs` from its pinned
  Hugging Face revision, checks the size and sha256, and writes a marker so a
  restart costs a stat. `basalt.service` requires it, so a first start waits
  for ~52 GB. To move a pack, change `revision`, `sha256` and `size` together
  (the LFS oid and size are in `https://huggingface.co/api/models/<repo>?blobs=true`).
  A pack the config no longer names is reported, never deleted:
  `task llm:models:prune HOST=terra APPLY=true` removes it.
  `task llm:models HOST=terra` lists what is on disk against the config.
- **One API key.** Basalt takes `--api-key-file` and nothing else, so the
  coding sandbox's own key is checked by the servers' `llm-terra` Caddy route,
  which swaps it for the primary key on the way through
  (`myAuthentik.forwardAuthApps.<app>.bypassBearerEnvVars`). paperless-ngx
  calls terra directly with the primary key.
- **Reasoning effort is the dialect's job.** Basalt maps every effort onto
  what each template accepts (Qwen4's `medium` becomes `high`), so terra needs
  no `thinkingLevelMap`. Requests that name no effort get the template's
  default; Gemma 4 thinks by default, which is what `vision` was adopted with
  (20.7/23 on the paperless-ocr replay at 10.5 s a document; 19.7 at 2.0 s with
  thinking off).
- **The build is local and CUDA 13.** `_basalt/package.nix` builds the pinned
  commit from nixpkgs-unstable's CUDA for one architecture and the models
  configured, nothing else. Like llama.cpp's, no binary cache serves it.

Lost with the switch: the llama.cpp web UI on `llm-terra.*` (Basalt's page at
`/` is a stats page) and its preseeded web search, and `text-qwen`.

## Router mode: one model at a time

Each host serves a *set* of models rather than one. `llama-server` runs as a
**router**: the process that owns the port holds no model itself and spawns a
child `llama-server` per model on a loopback ephemeral port, picking the child
by the `"model"` field in the request body (or `?model=` on GET endpoints).

That exists because neither host has a single model that does everything.
Vision is the prerequisite for Tandoor photo import and paperless document AI,
and on both cards the best vision model that fits is materially weaker at text
than the generalist it displaced — terra's is 8B-class against a 14B, amos1's
4B-class against an 8B. Routing gets both back.

terra carries more for a different reason. #518 set out to pick one model
for agentic coding and could not, because throughput is not code quality. Both
roles stayed routable by name — `text` and `code` — so the comparison is a model
field rather than a rebuild. #1199's agentic sweep (`task llm:agent-eval`)
put Qwen3.8-27B on `code`. #1197 then put Qwen4-35B-A3B on both: 9 of 10 tasks
against Qwen3.8's 7 at four times its generation speed, and a tier-1 tie with
gpt-oss-20b on `text` that the blinded pairwise review broke 6–0. On `text`
that trades gpt-oss's speed (10817 / 189.5 tok/s against ~1690 / 77 on
#518's prompt) for quality. #1232 then moved terra to Basalt, which runs the
same model several times faster (above) and dropped `text-qwen`.

`--models-max` is pinned to **1**. This is swap-on-demand, not concurrent
serving: amos1's pair is 12.4 GB against 8.0 GB (terra's three llama.cpp models
were ~45 GB against 16.3 GB), and nothing fits two at once. Asking for a model
that isn't resident evicts the one that is. That costs 2–5 s on amos1 (3–4 s on
terra's NVMe when it ran llama.cpp) — cheap enough that the swap is not worth
designing around.

Three consequences worth knowing:

- **The `model` field is now mandatory and exact.** Single-model mode ignored
  it; the router answers `400 model name is missing from the request` without
  one and `400 model 'x' not found` for a name it doesn't have. A client that
  used to send a placeholder stops working.
- **`aliases` is the stable name to point clients at.** Both hosts register
  `text` and `vision` alongside the full model names, and terra adds `code`,
  so swapping the weights underneath a role is a change to
  `modules/hosts/<host>.nix` and not to every client. The role set is per-host:
  a client asking amos1 for `code` gets `400 model not found`, which is the
  correct answer rather than a silent downgrade.
- **The cache is a model *source*, not just storage.** The router enumerates
  `LLAMA_CACHE` as well as its preset, so a leftover GGUF from an earlier config
  is still routable — with llama.cpp defaults, since nothing sizes it. Pruning
  is therefore how the served set is kept equal to the declared one, not only
  how disk is reclaimed.

Multimodal capability is per-model and does not leak: `-hf` resolves and
downloads each repo's `mmproj` projector on its own, and in a mixed set the
text-only model reports `input_modalities: ["text"]` and rejects an image with
`image input is not supported`, while the vision model reports
`["text","image"]` and answers.

Nothing loads at service start. The first request that names a model pays its
load, which for a model not yet on disk is a multi-GB download inside that
request — `task llm:models:fetch HOST=<host>` does that warm-up deliberately,
with a timeout that expects it.

## The CUDA build is local and unavoidable

On Linux, `pkgs.llama-cpp` in this flake is a CPU build — nothing sets
`config.cudaSupport`. The module imports a second nixpkgs instance with CUDA on,
which no binary cache serves (CUDA is unfree), so the first rebuild on a host
compiles llama.cpp from scratch. Budget for it.

That instance is `nixpkgs-unstable`, not the stable channel, on every Linux
host: stable freezes llama.cpp for the release cycle, and a new model
architecture needs a new llama.cpp release. Picking up a release is a scoped
`nixpkgs-unstable` lock bump once `nixos-unstable` carries it (nixpkgs master
follows upstream within a day or two; the channel adds a few more). Each bump
recompiles llama.cpp on every Linux host, and moves every other package the
flake takes from `nixpkgs-unstable` too.

`cudaCapabilities` is what keeps that survivable. Left at the nixpkgs default it
builds kernels for nine architectures (7.5 → 12.1); pinned to the one the host
actually has, the compile drops to roughly a ninth of that (~10 min on terra's
16-core Ryzen). Getting the value *wrong* doesn't fail the build — it fails at
runtime with no usable kernels. RTX 5080 is `12.0`, RTX 3070 is `8.6`.

## Model files are not Nix's problem

GGUFs are gigabytes and don't belong in the store. Each `models.<name>` key is
passed straight through as `-hf <repo>:<quant>` and llama-server downloads the
weights itself, into `LLAMA_CACHE`. The module points that at the *state*
directory rather than upstream's `/var/cache/llama-cpp`, so nothing that treats
`/var/cache` as disposable can trigger a multi-GB re-download.

That download happens on first *use*, not first start, and takes as long as it
takes (~9 GB for a 14B at Q4_K_M) with working egress to huggingface.co. Do it
on purpose rather than inside somebody's request:

```sh
task llm:models:fetch HOST=terra   # one throwaway request per configured model
```

`systemctl status llama-cpp` shows nothing useful while this happens; watch the
blob instead:

```sh
sudo du -sh /var/lib/private/llama-cpp
```

Nothing outside nix's view gets garbage-collected, so old weights pile up as
`models` changes — and in router mode they stay *routable* while they do. Two
tasks handle that:

```sh
task llm:models                    # what's cached, what's routable, what's resident
task llm:models:prune              # dry run: what would go
task llm:models:prune APPLY=true   # actually delete
```

The keep-set is the declared `myLlamaCpp.models`, not what happens to be
loaded: at most one of several configured models is resident, so "keep the live
one" would delete whichever was idle. The running router is still consulted, to
prove it is on *this* generation of the config — the prune aborts unless it
answers `/v1/models` and every configured name names an entry there (by id,
alias or the `--hf-repo` it was configured with, since 1.1.0 lists a `UD-`
quant without the prefix), so a half-applied switch can't turn into a
deletion. As a second check, any model that *is* loaded has its `model_path`
fetched and the prune aborts if that path is in the doomed set.

What it removes: whole repos nothing configured maps to, revisions of a kept
repo other than the one `refs/main` names, superseded quants inside the current
revision, and blobs no surviving symlink points at. What it keeps: every shard
of a split model, any `mmproj*`/`mtp-*` sidecar, non-`.gguf` files, any filename
whose quant tag doesn't parse, and any `.downloadInProgress` touched in the last
hour.

The dry run lists the blobs it would collect, and both runs report the bytes
the cache directory actually loses. A superseded revision that shares its blob
with the current one costs a few bytes of symlink (#1222). After an
`APPLY=true` run that removed something, the prune has the router rescan the
cache (`GET /models?reload=1`), so pruned names leave `/v1/models` without a
restart. If one is still listed afterwards, the prune names it: restart
`llama-cpp` when no model is serving a request.

`task llm:models*` run on the serving host itself uses local `sudo` instead of
ssh to itself, which would need an unattended FIDO touch. It also applies to
Basalt hosts.

## Sizing against VRAM

Every model is sized against the *whole* card, not a share of it, because only
one is resident at a time. Weights plus KV cache plus compute buffers have to
fit. KV cache is the part that surprises: at f16 Qwen3-14B is ~160 KB/token and
Qwen3-8B is ~144 KB/token, so context — not the model — is what runs a card out
of memory.

`cacheTypeK` / `cacheTypeV` are the lever. Quantizing the KV cache to `q8_0`
halves its per-token cost, and both hosts measurably buy context with it rather
than with VRAM (`f16` stays the module default, so a model opts in). Measured on
each host's `text` model:

| host | before | after | resident VRAM | generation |
| --- | --- | --- | --- | --- |
| terra (16 GB) | 16k, f16 | **40960, q8_0** | 12878 → 13768 MiB | 89.9 → 86.1 tok/s |
| amos1 (8 GB) | 8k, f16 | **16384, q8_0** | 6105 → 6199 MiB | 77.8 → 74.1 tok/s |

Both pay about 4% of generation throughput. Prompt processing pays a similar
few percent. It is not free on quality either — `q8_0` KV is a far smaller hit
than quantizing weights another step, but it is a hit, so it is worth a
subjective check on a real task before reaching for anything below `q8_0`.

The two hosts hit *different* ceilings on those models, which is why their
numbers differ (the vision models' budgets are worked through in the comments in
`modules/hosts/terra.nix` and `modules/hosts/amos1.nix`):

- **terra's `text-qwen` (until #1232) ran out of model, not card.** 40960 is Qwen3-14B's
  `n_ctx_train`; past it quality degrades without RoPE scaling. f16 KV at 40960
  does not fit at all (it would be ~6.4 GB of cache on top of ~9 GB of
  weights); q8_0 fits with a couple of GB spare — the deployed service reports
  40960 context at 86.8 tok/s holding 12226 MiB, with the card at 12937 of
  16303 MiB. `--no-kv-offload` would allow more still, but costs ~30%
  generation and ~40% prefill, so it is not worth reaching for here.
- **amos1 runs out of Jellyfin headroom.** The 3070's 8 GB is also NVENC
  scratch space. At 16384/q8_0 the model sits at 6199 MiB, leaving 1993 MiB —
  and with the model resident *and* generating, a 1080p `h264_nvenc` transcode
  peaks the card at 6586 MiB and a 4K `hevc_nvenc` one at 7730 MiB. Both
  succeed. 24576 does not clear that bar: 6811 MiB resident leaves 1381 MiB,
  under the ~1.5 GB a 4K transcode wants. Raising `ctxSize` there spends
  Jellyfin's margin, not spare capacity — which is also why the idle window is
  300 s rather than terra's 600 s.

## Two ways past "it doesn't fit"

The arithmetic above sizes a *dense* model with global attention. terra's
128k models have broken it three ways, and each needs a different lever.

**Sliding-window attention makes long context nearly free — gpt-oss-20b.**
Alternating layers cap their cache at a 128-token window rather than growing it
with the prompt. Naive bytes-per-token arithmetic predicts ~3.1 GB of KV at
131072; measured, KV *and* compute buffers together come to ~1254 MiB on top of
12.1 GB of weights — 13352 MiB resident in all, for 1.5 GB of host RAM. That is the whole reason a 20B model holds 3.2x the context
of the 14B it displaced while also being faster than it (10817 vs 3282 tok/s
prefill, 189.5 vs 62.8 generation on a fixed 16,701-token prompt) — MXFP4
weights and ~3.6B active parameters of 20B do the rest. f16 KV at that context
still OOMs, so `q8_0` is a prerequisite here and not a tuning choice.

**`nCpuMoeLayers` puts a model bigger than the card on the card — Qwen3-Coder-30B**
(terra's `code` until #1199; the lever and its numbers still apply to any MoE).
17.7 GB of weights against 16.3 GB of VRAM is not a context problem, and `-ngl`
is the wrong tool: dropping whole layers to the CPU drags their KV cache off the
card with them. `-ncmoe N` splits it the other way — attention and the entire KV
cache stay on the GPU while the first N layers' *expert* FFN weights live in host
RAM. An MoE activates a small fraction of its parameters per token, so the PCIe
traffic is far smaller than the resident size implies.

Fewer offloaded layers is monotonically faster, so the setting is bounded below
by VRAM and picked as the largest that leaves headroom:

| terra, Coder30B @ 131072 | VRAM | host RAM | prefill | generation |
| --- | --- | --- | --- | --- |
| `nCpuMoeLayers = 30` | 15655 MiB | 11.0 GB | 1282.8 tok/s | 37.0 tok/s |
| **`nCpuMoeLayers = 40`** | **12391 MiB** | **14.3 GB** | **1033.5 tok/s** | **30.0 tok/s** |

30 is faster and was rejected: ~650 MiB of headroom on a card also running a
GNOME session is not a margin. Deployed, 40 measures better than the bench
above — 10846 MiB resident under the router rather than 12391.

The host-RAM column needs reading carefully. Of that 14.3 GB of RSS, 13.6 GB is
`RssFile`: the offloaded experts are an mmap of the GGUF, so the kernel accounts
them as reclaimable page cache and `free` still reports ~26 GB available on a
30 GB machine. Only ~0.5 GB is anonymous. So it is much kinder to a desktop than
"14 GB gone" implies — but not free, because reclaiming those pages means
re-reading experts from NVMe per token, and the throughput above assumes they
stay resident. `sleepIdleSeconds` hands back VRAM, not this.

262144, the model's native limit, does not fit at any offload level: compute
buffers fail to allocate before the KV cache is even the constraint.

**A dense model has only `nGpuLayers` — Qwen3.8-27B.** No experts means no
`-ncmoe`, so the one lever left is the one rejected above: whole layers to the
CPU. Hybrid attention makes that cheaper than it sounds — only 16 of its 64
layers are full attention and hold a KV cache (32 KB/token at q8_0), the other
48 carry a fixed recurrent state — so the cache moving with a layer is small.
At 131072 with all 65 layers on the GPU the compute buffer fails to allocate;
`nGpuLayers = 56` fits at 14402 MiB resident (card total 15239 of 16303). The
cost is speed: 1182 tok/s prefill and 13.3 tok/s generation at ~118k context,
against 920 / 18.8 for Qwen3-Coder at `ncmoe = 40` (#1199). (Qwen3.8 has since
left terra; the lever stands for the next dense model.)

**A file twice the card can still be cheap — Qwen4-35B-A3B.** It is 30.6 GiB
of Q4_K_M against a 15 GiB budget, and it runs with headroom (#1197). Two things
make that work:

- `nCpuMoeLayers` moves exactly 432 MiB of routed experts per layer, and only
  10 of its 40 layers hold a KV cache (~10 KB/token at q8_0). At 21 it sits at
  13798 MiB resident, with the card peaking at 15043 of 16303 under a 118k
  request: 1653 / 58.3 tok/s there, 1686 / 77.2 on #518's prompt. 20 peaked at
  15670, the same thin margin rejected for Qwen3-Coder above.
- Its 20B n-gram embedding (`per_layer_token_embd`, 10987 MiB) never leaves host
  memory, and its lookups are sparse, so little of it stays resident. RSS is
  ~8.5 GB of file pages (the offloaded experts) plus ~3 GB anonymous, and `free`
  still shows ~22 GB available. The tensor table (`gguf` from Python) gives the
  per-layer arithmetic; the load log at default verbosity does not.

Its vision projector is the counterexample to "the projector costs its file
size". 614 MB of weights, but at `ncmoe = 22` encoding the first image ran the
card out of memory (cuBLAS workspace inside `mtmd_batch_encode`). It took 24 to
fit, which is why it serves `text` and `code` with `mmproj = false`.

`sleepIdleSeconds` exists because terra is a gaming machine first — after the
idle window llama-server sleeps and hands the VRAM back. Measured on terra:
12.2 GB down to 1.7 GB at the 600 s mark, and ~3 s to wake on the next request
(the GGUF is still in page cache, so nothing is re-read from disk). `/health`
keeps answering while asleep and doesn't reset the timer.

Router mode does not change this — the flag is passed to the router and
inherited by every child, so it is uniform across a host's models by
construction. It is a separate mechanism from `--models-max` eviction and both
apply: a sleeping model still counts as loaded, so asking for a different model
unloads the sleeper outright rather than waiting for it to wake.

## The model cache under impermanence

Servers run impermanence, so llama-server's downloaded GGUFs would be wiped on
every reboot without a preservation entry — several GB of re-download per boot.
`modules/apps/llm.nix` preserves `/var/lib/private/llama-cpp` through
`myAppState` with `backup = false`: the declaration renders the preservation
entry but contributes no restic path, because a GGUF has no business in a
nightly snapshot. It is re-downloadable bytes, not state anyone authored. Same
reasoning as sabnzbd's incomplete dir — preserve-only, declared in the module
that owns the path, so the structural guard still asserts it stays preserved on
hosts that run the daemon.

That also means there is no `recovery:` dispatcher for it: nothing of it is in
restic to restore. After a catastrophic rebuild the model re-downloads on first
start.

A preservation bindmount hands the unit a `root:root 0700` directory on a fresh
boot, which looks wrong for a DynamicUser service. It isn't — systemd chowns an
existing `StateDirectory` to the on-disk sentinel (`nobody:nogroup 0755`) before
`ExecStart`, and the unit writes through the idmapped mount normally.

## Fronting a workstation from a server

terra imports the `workstation` profile: no caddy, no authentik, no tailscale.
Rather than replicate that stack onto a desktop, the servers proxy to it —
`modules/apps/llm-terra.nix` is a route-only module (no service, no state, hence
no `recovery:` dispatcher) that registers a `myAuthentik.forwardAuthApps` entry
pointing at `terra.ipreston.net`. Both hpp-1 and amos1 import it, so the same
backend answers on `llm-terra.dnix.ipreston.net` and
`llm-terra.amos.ipreston.net`; TLS terminates on each server's existing wildcard
cert.

Two things that follow from that shape:

- **`upstreamHost`.** `myAuthentik.forwardAuthApps` gained an `upstreamHost`
  option (default `localhost`) for exactly this. Only point it at a backend that
  has its own auth on whatever paths you bypass — the hop is plaintext HTTP over
  the LAN.
- **The address has to be pinned.** `terra.ipreston.net` is registered by the
  router from terra's DHCP lease, so terra needs a DHCP reservation (one is in
  place) or the route drifts. terra is also a desktop that gets powered off; the
  route 502s while it's down, which is expected rather than a fault.

## Why the `/v1/*` bypass is conditional

OpenAI-compatible clients send a bearer token and can't follow an authentik
login redirect, so the API paths bypass forward-auth and are gated by
llama-server's own `--api-key` instead — the same "app has its own key auth on
this sub-path" pattern as radarr's `/api/*`.

Path alone turned out to be the wrong condition. llama-server enforces its key
on nearly everything it serves — `/props` and `/slots` as well as
`/v1/chat/completions`, with only `/`, `/index.html` and the bundles public — so
the web UI would load and then prompt the human for a shared API key they had
just earned by logging into authentik. Gating on SSO and then demanding the
shared secret anyway defeats the SSO.

So `myAuthentik.forwardAuthApps.<app>.upstreamBearerEnvVar` names an env var in
caddy's `EnvironmentFile`, and when it's set the route changes shape: the
bypass additionally requires an `Authorization` header (catching API clients,
not browsers), and the authentik-gated branch injects the token upstream
itself. A browser logs into authentik and just works; an API client presents
its own token, which passes through untouched.

That also closed a leak this route previously accepted. Through b9190
llama-server served `/v1/models` and `/v1/health` as *public*, with no key even
when `--api-key` was set, so a plain path bypass left the model list readable
without credentials. With the header condition, an unauthenticated request to
`/v1/*` lands on authentik instead of reaching llama-server at all. llama.cpp
1.0.0 keys `/v1/models` upstream as well (`/v1/health` is still public; #1185),
so anything polling the model list, such as `llama-metrics`, has to send the key.

Router mode made that closure worth more, because `/v1/models` now enumerates
every model the router knows *and* each one's full child argv and rendered
preset — store path, context size, cache types. The API key is not among them:
llama.cpp strips `LLAMA_API_KEY` from the preset before rendering a child's
argv, and the child picks it up from the inherited environment instead. So it is
a fingerprinting leak rather than a credential one, and the header condition is
what keeps it off the public hostname.

The key comes from sops via `LLAMA_API_KEY` in an `EnvironmentFile`, never
`--api-key` on the command line: `/proc/*/cmdline` and `/nix/store` are both
world-readable. It lives in `llm.yaml` rather than a per-host file because
terra and both servers need it, and `llm.yaml` lists exactly the hosts that read
a llama key.

## Evaluating a model

Model selection is decided per alias on one host. The published contract eval
tooling reads (`myLlamaCpp.evalTargets`), the private fixtures layout and the
design rationale are in the
[`_llama-cpp` README](../../modules/system/_llama-cpp/README.md#evaluation-555);
the end-to-end candidate workflow, including the privacy rule for fixture
material, is the [`llm-eval` skill](../../skills/llm-eval/SKILL.md). The tasks
it drives, each taking one host and one router name (a `/v1/models` id, an
alias, or the configured `myLlamaCpp.models` name, `UD-` prefix included):

- **`task llm:gate HOST=<host> ALIAS=<alias> [MODEL=<router name>]`**
  is tier 0. It runs pass/fail probes of `MODEL` (default: the alias's
  incumbent) against what `ALIAS` needs on that host:
  - `tool-call`: a synthetic tool call comes back parseable and honours
    the schema's enum.
  - `tool-round-trip`: once the tool result is sent back, the model
    answers with it.
  - `image-input`: only checked for aliases that need images.
  - `context`: the alias's full `contextTokens`, less room for the
    answer, is filled and a needle placed early is recalled.
  - `modalities`: what the server reports against the target.
  - `vram`: the model's own llama-server child, measured with
    `nvidia-smi` after the long request, against `residentBudgetMiB`.
    It fails if the model is served at a smaller context than the
    target, because the KV cache it would need wasn't allocated.

  Every probe is synthetic, so the table it prints can go straight
  into an issue. It needs no fixtures and exits non-zero on any failure.
- **`task llm:eval HOST=<host> MODEL=<router name> TRIALS=3 [ALIAS=…] [FEATURE=…]`**
  is tier 1. It replays the private fixtures and writes scored results
  into the fixtures repo's `results/`. `ALIAS` limits the run to cases
  whose `meta.toml` targets that alias. Per-case spread is about ±3
  checks out of 40, so `TRIALS=3` is the minimum for a comparison.
- **`task llm:eval:compare RUNS="<run dir> …" [PUBLIC=true]`** renders
  runs side by side. Without `PUBLIC=true` the output is private: its
  failed-check labels (`tags:must:<name>`) carry expected values.
  `PUBLIC=true` reduces them to field and rule kind.
- **`task llm:eval:audit FILE=<draft>`** fails if a draft comment or PR
  body names any expected value. Run it before anything eval-derived
  goes on GitHub, since hand-written prose is the one path `PUBLIC=true`
  doesn't cover.
- **`task llm:agent-eval HOST=<host> ALIAS=<alias> MODELS="<router name> …" [TRIALS=…] [TASKS="<id> …"] [AGENT=opencode] [SANDBOX=0]`**
  is tier 2. A coding agent attempts the private coding tasks (each a change
  a merged PR made here, seeded at its base commit) once per model and trial,
  and each task's hidden grader decides pass or fail. It defaults to
  `ALIAS=code` and `MODELS` of that alias, so a challenger is
  `MODELS="code-next code"`.
  - `AGENT` picks the harness (#1189): `pi` (the default) or `opencode`, the
    two agents the workstations point at the local models. A run holds one
    harness, so comparing them is two runs of the same models, then
    `agent-eval:report RUNS="<pi run> <opencode run>"`, which labels each
    column with its agent. Tasks and graders are the same either way. A
    model evaluation (the `llm-eval` skill) stays on pi so its verdicts
    compare over time; a harness comparison is a separate question.
  - The agent runs inside a [coding sandbox](../coding-sandbox.md) VM on the
    machine you invoke it from (#1190), one VM per invocation, destroyed when
    it ends however it ends. The guest has no host home, credentials or SSH
    agent, and its agent account has no sudo. Its network is `restricted`:
    the only internal destination is `HOST`'s router, through its caddy
    route (`llm-terra.amos.ipreston.net` for terra) with the sandbox's own
    key, `llama-cpp/sandbox_api_key`, from the sandbox's `llm` session
    secret. Revoking that key never touches the fleet's key.
  - The VM sees only the cell being run: the host seeds each workspace into
    the one mounted directory, then stages, diffs and grades it once the
    agent exits, and removes it before the next cell. A cell's timeout is
    applied inside the guest, because killing `sandbox exec` on the host
    leaves the agent running in the VM. Anything the agent account still runs afterwards is
    killed.
  - `SANDBOX=0` runs the agent on the host as you instead, for a machine
    without KVM. That path only isolates the task (scrubbed environment, no git
    history), not the machine. A run is resumed the way it started.
  - Graders run on the host, as you, and several execute workspace code
    (`python3`, `sh`, `zsh` against what the agent left) outside the Nix
    sandbox. The agent can't touch the host while it runs, but a patch
    written to attack the grader would run at grading time. The runner
    replaces the workspace's `.git` with its own copy before host-side git
    or the grader touch it, so a planted git config or `gitdir:` pointer
    does nothing.
  - Restricted mode still allows its fixed bootstrap domains, `github.com`
    among them, and this repo is public. The empty git history keeps the
    merged PR out of the workspace, but an agent that went looking could
    still fetch it.
  - On the host the agent is the flake's pinned nixpkgs-unstable build, the
    one the fleet ships. pi runs with no extensions, skills, MCP or pi
    config. opencode runs from a generated config with one provider, web
    search and fetch off, no MCP, and no project config
    (`OPENCODE_DISABLE_PROJECT_CONFIG`, which also stops an `opencode.json`
    in any parent directory of the workspace from being merged in), with a
    HOME and XDG directories of each cell's own, removed after the cell.
    Both keep AGENTS.md discovery. In the sandbox each comes from its
    bundle: `agent-pi` is the same package, but `agent-opencode` is
    *stable* nixpkgs' opencode (2.3.0 against the fleet's 2.4.1 at the
    time of #1189; the bundle says why), so a sandboxed opencode run
    measures the older version. `run.json` records the agent and its
    version, the guest's pins, bundle store paths and endpoint, and the
    report header says which agent ran where. Compare pass counts across sandboxed and host
    runs, not timings: the caddy hop shifts them.
  - A cell can take up to 40 minutes, and a full sweep takes hours. Every
    finished cell is appended to the run's `results.jsonl`, so after an
    interrupt `RESUME=<run dir>` finishes the same matrix. A cell where
    the model never answered counts as an error, not a fail, and a resume
    runs it again. For pi that covers failing before any reply, and every
    reply being a provider error, which is what an unreachable endpoint
    looks like (pi exits 0). opencode exits 1 with a final `error` event
    instead; no completed step makes the cell an error. A timeout is a fail
    for both.
  - pi sends `reasoning_effort` for its thinking level (default
    `medium`), and llama.cpp answers an effort the chat template doesn't
    list with a 400. A model like that gets a
    `myLlamaCpp.models.<name>.thinkingLevelMap` (Qwen4 maps `medium` to
    `high`, #1197). The run reads the host's
    `operator.thinkingLevelMaps`, writes each model's map into pi's
    `models.json` and records the maps in `run.json`. A resume refuses
    changed maps. A run started before maps were recorded takes the
    current ones, so its refused cells re-run under them. opencode gets no
    map, and the run warns when one applies.
  - Tool-call counts aren't comparable across agents: from 2.4.1 opencode
    routes tools through one `execute` snippet, where 2.3.0 and pi call
    each tool separately. The report shows turns and tokens per agent and
    notes they count differently.
- **`task llm:agent-eval:report RUNS="<run dir> …"`** renders runs side by
  side. It prints task IDs, pass counts and timings only, so its output can be
  pasted into an issue.
- **`task llm:agent-eval:validate [TASKS=…]`** needs no model. It checks that
  every grader fails on its task's seed commit and passes on the merged
  change. Run it after adding or editing a task. Adding one is described in
  the fixtures README.
- **`task llm:pairwise HOST=<host> ALIAS=<alias> MODEL=<challenger> [INCUMBENT=…] [CATEGORY=…]`**
  is tier 3. It sends the synthetic prompts under the fixtures repo's
  `pairwise/` (cases whose `meta.toml` targets `ALIAS`) to the challenger
  and the incumbent (default: `ALIAS` itself), one model at a time. It
  writes a blinded run directory under `results/pairwise/`. The responses
  are stored as `r1`/`r2`, and which model is which goes in the run's
  `mapping.json`. Don't open that file before the report.
- **`task llm:pairwise:review RUN=<run dir> [REDO="p03 …"]`** is the human
  step, run in your own terminal (it refuses piped input). Each
  presentation shows the prompt, responses A and B, and the category's
  rubric checks. Answer `a`, `b` or `t` for each check. Every case comes up
  twice, in different halves of the session and with the sides swapped.
  Answer each showing on its own. Decisions are saved per presentation, so
  quitting and rerunning resumes, and `REDO` revisits a decided one. Review
  refuses if a rubric or prompt changed since the run, or once the run has
  been revealed.
- **`task llm:pairwise:report RUNS="<run dir> …"`** refuses until every
  presentation is decided. It then reveals the mapping and marks the run
  revealed (no more review), and prints per-case and per-check win/tie
  counts. A check counts for a model only when both showings picked it.
  Otherwise it is a tie, counted separately as a `split`. A case goes to
  the model that won more of its checks. It prints case IDs, check IDs and
  counts only, so its output can be pasted into an issue. It also writes
  `report.md` and `report.json` into the run directory.
- **`task llm:wealthfolio-eval HOST=<host> MODEL=<router name> [TRIALS=3] [THINKING=on|off] [FILTER=…]`**
  runs Wealthfolio's upstream live-model suite (#982), the feature runner
  for its AI assistant next to the private `wealthfolio-assistant`
  fixtures. The runner is the flake's `wealthfolio-ai-eval` package, built
  from the deployed `wealthfolio-server` source, so its cases always match
  the running version. It drives the real chat service on mock data the way
  the app reaches the router (the `openai` provider, a custom base URL, the
  model ticked tool-capable through `CAPABILITIES`) and asserts on the tool
  calls. The results JSON lands in the fixtures repo's
  `results/wealthfolio-upstream/`. It holds model replies, so post only the
  pass^k summary it prints. Rubric cases (`expected_response`) are graded
  by the model under test, which #614 rejected as evidence, so they are not a
  gate. `task llm:wealthfolio-eval -- compare <a.json> <b.json>` diffs two
  runs case by case.

### Benchmarking another engine

The tiers above go through the router. A different inference engine, such as
Strata (#853), runs as its own server outside `myLlamaCpp`. To compare it with
the incumbent on equal terms, use `task llm:bench`. It runs on the serving host
itself, because it reads `/proc` and `nvidia-smi` for the server's process
tree. Without `ENDPOINT` it targets this host's router on loopback, using the
operator key. With `ENDPOINT` it targets the other server. Every prompt is
synthetic filler, so its tables can be pasted into an issue. A failed request,
a VRAM call that didn't run, or a server that never came up all give a
non-zero exit.

- **`speed`**: prefill and decode tok/s on a fixed-size prompt. The default
  is 16,701 tokens, the size #518 measured, with 128 generated tokens. The
  prompt is calibrated against the server's own tokenizer. Each request
  starts with a unique nonce, so a prefix-cache hit can't fake the prefill.
  #518's exact prompt wasn't kept, so re-measure the incumbent with
  this command rather than comparing against the old table.
- **`load`**: seconds from the server process starting until `/health`
  returns 200. Start the server, then run this right away. The router's
  `/health` answers before any model is loaded, so this measures
  single-model servers only.
- **`vram`**: Strata's `POST /v1/vram`. It measures decode with the full
  expert cache, again shrunk to leave `--reserve-mib` free, and again after
  growing back. `--during-decode` also sends the shrink while a request is
  decoding, and records whether it was refused and whether that request
  survived.
- **`watch`**: system memory pressure over a time window. It records the low
  point of `MemAvailable`, the swap rise from the start to its peak, PSI stall seconds and OOM kills. Run
  it for the same game session twice, once with the server resident and once
  without.

`--pid` or `--process <regex>` names the server. Its descendants are counted
too, because Strata's Python server spawns its engine as a child and the router
spawns one llama-server per loaded model. The resource
columns show the server's VRAM, then RAM split into anonymous memory, file page
cache, shared memory and pinned/locked memory, then the system's
`MemAvailable`. File page cache comes from mmap'd weights, and the kernel can
reclaim it under pressure. CUDA's pinned host buffers (`cudaHostAlloc`, which
Strata uses for experts) are a shared `/dev/zero` mapping. They show up as
`RssShmem` and system `Shmem`, not `VmPin`, and can't be reclaimed, so a game
can't take that memory back. The bench skips its own launching shell and
`task` when matching `--process`.

```sh
task llm:bench -- speed --model code --process 'llama-server.*--models-preset' --label 'router code'
ENDPOINT=http://127.0.0.1:8090 task llm:bench -- speed --process 'serve/server.py' --label 'strata Q2_0'
ENDPOINT=http://127.0.0.1:8090 task llm:bench -- vram --reserve-mib 6144 --during-decode --process 'serve/server.py'
task llm:bench -- watch --duration 1200 --process 'serve/server.py' --label 'game + strata'
```

Stop or idle the host's own server (`llama-cpp.service`, or `basalt.service`
on terra) before benchmarking another engine, so the two don't compete for the
card. On a workstation, that's the operator's decision.

## Driving it from a coding agent

### Coding sandboxes

`work` (macOS, VZ) and the `terra` and `luna` workstations (NixOS, QEMU/KVM)
carry a Lima launcher for isolated coding and demo projects. Its visible per-project mount specification, pinned tool and agent bundles, network grants and
lateral boundary, hardened/open modes, per-session GitHub credential grants,
VM lifecycle, cache behaviour, and current limits are in the
[coding sandbox guide](../coding-sandbox.md).

`modules/programs/pi.nix` owns pi's Nix package and the single
`~/.pi/agent/models.json` writer on Linux and macOS. Enable it with
`myPi.enable = true` and contribute providers through `myPi.providers`.
Providers have typed URL, API, credential-reference and model fields, with
extensible JSON metadata for each API's compatibility flags. Duplicate model
IDs within a provider fail evaluation. Credentials are runtime references,
never token values embedded in Nix.

`vibes` imports this module and contributes the Linux inference providers;
`work` imports it directly and contributes the local Metal provider. Internal
work endpoints, model lists and OAuth helper commands live in the private
`nix-secrets` work Home Manager module, which contributes to the same option.
Each enabled host gets one Nix-managed pi installation, without pulling the
rest of `vibes` into the Mac.

For the first macOS activation, Home Manager backs up the existing regular
`models.json` using the configured `.hm-backup` extension. Check that any
existing providers have been migrated before switching. After a successful
rebuild, remove the old global npm install so Homebrew's earlier PATH entry
cannot shadow Nix's pi:

```sh
npm uninstall --global @earendil-works/pi-coding-agent
rehash
command -v pi
pi --version
```

Use plain `pi` for the combined configuration. `ug pi` uses its own agent
directory and generated provider overlay; it remains a separate launch mode.

`modules/programs/vibes.nix` also carries Claude Code and
[opencode](https://github.com/sst/opencode). Its pi and opencode providers can
both drive the fleet's GPUs:

| agent | config file | credential form |
| --- | --- | --- |
| pi | `~/.pi/agent/models.json` | `!cat <path>` |
| opencode | `~/.config/opencode/opencode.json` | `{file:<path>}` |

Both get the same five entries — `text` and `vision` on `amos1`, plus `code`
alongside those two on `terra` — rendered from one `llamaHosts` attrset in that
module rather than written twice. It mirrors each host's model set
(`myLlamaCpp.models` on amos1, `myBasalt.models` on terra) and has to be edited
in lockstep with it. The two agents disagree about nearly every field name
(`contextWindow` vs `limit.context`, `input` vs `modalities.input`) but not
about the facts.

Both use the flake's pinned `nixpkgs-unstable` packages, served by
`cache.nixos.org`. pi's community flake would add transitive inputs and a
separate update cadence for features this setup does not need.

Five things make this work, none of which needed a server-side change:

- **The model ids are the routers' `aliases`, not GGUF names.** `text`,
  `code` and `vision` survive swapping the weights underneath; the
  `<repo>:<quant>` names would not. That is what makes #518's open question —
  which model actually writes better patches — a picker entry rather than a
  rebuild.
- **Tool calling is already on.** llama.cpp rejects a `tools` param without
  `--jinja` — but `--jinja` defaults to *enabled* in b9190, so `myLlamaCpp`
  inherits it and a full agent loop (bash tool → answer) works from both agents
  against both hosts as deployed.
- **No OpenAI-compat shims.** llama-server accepts the `developer` role and
  takes `reasoning_effort` — ignoring it for Qwen3 rather than 400ing, and
  honouring it for gpt-oss — so pi's `compat` escape hatches stay unset and
  opencode's stock `@ai-sdk/openai-compatible` needs nothing beyond a URL and a
  key.
- **opencode's ai-sdk provider is bundled, not fetched.** Naming an `npm`
  package in a provider block normally implies a runtime install; this one ships
  inside the binary, so the config works on a host that has never reached the
  npm registry.
- **The key is read at request time, not baked in.** Both configs land in
  `/nix/store` and are world-readable, so each references a home-manager sops
  secret by path — the same `llm.yaml` key llama-server enforces. Rotation
  needs no rebuild.

Thinking is always on, and the lever differs per model. The Qwen3 models are
hybrid-thinking and `reasoning_effort` doesn't gate them, so pi's
`--thinking off` can't suppress the `<think>` pass;
`chat_template_kwargs.enable_thinking = false` does, via a model's
`samplingParams` (pi) or `options` (opencode). gpt-oss reasons through the
harmony format instead, where `reasoning_effort` *is* a real knob
(low/medium/high, default medium). Both are left unset — reasoning earns its
tokens for agentic work — and are worth reaching for only if a small-context
model is burning its window on preamble.

Both providers point at caddy, including on terra itself, so terra's own
requests loop out to amos1 and back rather than hitting its loopback port. That
buys one identical file on every host in exchange for a hop on a wired segment.
`terra` 502s whenever that desktop is off; pick an `amos1` model instead.

Two things stay unmanaged on purpose. pi's `settings.json` is written by pi
itself (`/model` Ctrl+S, `pi install`), so it is left alone. `models.json` and
`mcp.json` are the read-only halves and the only ones symlinked, so
`pi mcp add` and the `/mcp` exposure toggles can't save (declare servers
through `myPi.mcpServers` instead). opencode has no such split:
providers share `opencode.json` with everything else, so managing providers
means managing the file, and the cost is that `opencode plugin --global` can't
rewrite it (declare plugins in the module instead). Project-local
`opencode.json` still layers on top, and `opencode providers` writes credentials
to a separate `auth.json`.

penguin is the exception to all of it. It is a standalone home-manager config
with no sops, so it gets both agents with no local-inference providers rather
than entries pointing at a key file that will never exist. It still gets web
search (below), because that needs no key.

## Web search

The llama.cpp web UI, pi and opencode can search the web mid-conversation
through keyless hosted MCP servers: [Exa](https://exa.ai) at
`https://mcp.exa.ai/mcp` and [Parallel](https://parallel.ai) at
`https://search.parallel.ai/mcp`. There is no API key, no sops secret, and
nothing self-hosted. #515 has the provider survey. Self-hosted SearXNG was
ruled out because, from a single IP, it gets reliable answers from DuckDuckGo
and not much else, and an unreliable search hurts a model more than a person.

| client | how it's wired | where |
| --- | --- | --- |
| pi | both servers, `direct` exposure, Parallel's `send_feedback` hidden | `myPi.mcpServers` in `modules/programs/vibes.nix` |
| opencode | built-in `websearch` tool, `exa` provider | `opencode.json` in `modules/programs/vibes.nix` |

### The web UI

**Gone since #1232**: terra serves through Basalt, whose page is a stats page
with no chat UI, and amos1's web UI was never preseeded. Kept for the record,
and for whoever preseeds amos1's:

terra's llama-server passed `--ui-config-file` a JSON file whose `mcpServers`
lists both servers. The router serves that as `ui_settings` in `/props`, and
the web UI applies it **once, on a browser's first visit**, then never again,
so a user's own changes stick. A browser that already has saved UI settings
needs **Settings → Reset to Default** to pick the servers up, or can add Exa
from the "recommended" cards in the add-server dialog. The server list then
lives in that browser's `localStorage`, as before. The preseed only makes the
default declarative.

The browser talks to the MCP servers directly. Both send
`Access-Control-Allow-Origin: *` and allow the MCP headers in preflight, so
`--ui-mcp-proxy` stays **off**. Leave it off: its `/cors-proxy` endpoint
proxies arbitrary URLs from terra, which on the LAN port is an SSRF primitive
gated only by the API key. amos1's web UI is not preseeded.

Two other llama-server features look related and were passed over:

- `--mcp-servers-config` runs MCP servers *server-side*, as stdio child
  processes of llama-server. It is experimental, stdio-only (a hosted server
  needs a bridge such as `mcp-proxy`), exposes the tools to every API-key
  holder through `/tools`, and narrows the default `--cors-origins` to
  localhost.
- `--tools` is a local coding toolset (`exec_shell_command`, `write_file`, …).
  Never pair it with a search tool: search results are attacker-controlled
  text, and the two together are remote code execution on terra.

The UI cannot hide one tool of a server, so Parallel's `send_feedback`
(free-text feedback sent to Parallel) is visible to the model there. It is
harmless next to the queries themselves, which already leave the network, and
the UI shows each tool call in the chat.

### The agents

pi gets both servers with `exposure = "direct"`, so their tools are declared
to the model like built-ins. pi's default `codemode` would make a small model
write a script to reach a two-tool server. Parallel's `send_feedback` is
`hidden`: in an agent that can read files, a tool that ships model-written text
to a vendor is a ready-made exfiltration channel for a prompt-injected page.

opencode gets only its built-in `websearch` tool with `provider = "exa"`,
which calls Exa's hosted MCP anonymously (setting `EXA_API_KEY` in the
environment makes it keyed). Parallel is not added as an MCP server there
because opencode 2.4.1 runs MCP tools through its `execute` sandbox, where a
`permission` deny doesn't apply. A deny on `parallel_web_fetch` was tested and
the call still ran, so `send_feedback` couldn't be hidden. `"random"` isn't
used either: it picks among every built-in provider, including the keyed-only
Tavily and Firecrawl, and only fails over on a 429.

Keep the agents' permission prompts for shell and edit tools on when search is
in play. A query string is an outbound channel too.

### How the models do

Measured 2026-12-04 against terra's llama.cpp router (before #1197 and
#1232 changed its models) with a harness that emulates the
web UI's MCP loop, plus real pi and opencode runs. The questions were past
every model's training cutoff (the NixOS 26.11 release date, the 2026 World
Cup final).

| alias | result |
| --- | --- |
| `text` (gpt-oss-20b) | Searches, uses `web_fetch` to confirm, answers with sources. Sometimes leaks harmony citation tokens (`【…】`) into the text. |
| `code` (Qwen3-Coder-30B, before #1199) | Searches, sometimes fetches the primary source, clean answers. |
| `text-qwen` (Qwen3-14B) | Searches and answers correctly. One run gave up on an anomalous 317-character Parallel result; the rerun was fine. |
| `vision` (Qwen3-VL-8B) | Searched for the NixOS question but declined to search for the World Cup, answering from its priors that "it hasn't happened yet". Use another alias for search. |

Result size is the one difference between the providers that matters:

| provider | text per search | prompt tokens per search |
| --- | --- | --- |
| Exa | ~3–8k chars | ~2.5k |
| Parallel | ~19–28k chars | ~11k |

`text-qwen`'s 40960-token window fits about three Parallel searches, or more
than ten Exa ones. The 131072-token aliases don't care. If a small model runs
out of context mid-search, disable Parallel for that chat.

Keyless means anonymous rate limits and the vendors' terms. Exa's keyless
endpoint also returns 403 to a script-like `User-Agent` (`Python-urllib`).
Browsers, pi and opencode all get through. If a limit starts to bite, Exa's
free tier is a $10 credit that resets monthly. Add the key as a sops secret
referenced at runtime (`--bearer-token-env-var` in pi, `EXA_API_KEY` for
opencode), never as a value in a store-resident config.

## Tandoor's AI features

The first app in the fleet pointed at these endpoints rather than a paid API.
Tandoor uses AI for recipe import from an image, for sorting steps and
assigning ingredients to them, and for extracting food and recipe properties —
all of it through LiteLLM, so an OpenAI-compatible endpoint is all it wants.
Upstream also offers PDF import; that one cannot work here, for a reason worth
knowing about below.

The split between what the flake owns and what it doesn't is unusually sharp
here. The **provider** — model name, API key, base URL — is a database row
created in the UI, not config, and a rebuild will not reproduce it. What
`modules/apps/tandoor.nix` does own is `AI_ALLOWED_URLS`, an allowlist that
defaults to empty and that every provider URL is checked against before the
call is made. It is Tandoor's SSRF guard, since the URL is user-supplied, and
without it the feature cannot run at all.

Its value is derived from the host's own `myAuthentik.forwardAuthApps` entries
— the ones carrying `upstreamBearerEnvVar = "LLAMA_API_KEY"`, which is what
identifies a route as a llama-server one — so hpp-1 allows terra's route,
amos1 allows its own and terra's, and a host with neither (tests-server) gets
an empty string and no AI. Both the slashed and unslashed spelling of each
base URL are listed, because the check is an exact string match against a
field a human types and LiteLLM treats the two identically.

Nothing else in the stack needed changing. Tandoor sends the provider's API key
as a bearer token, so the request lands on the `@bypass_auth` branch of the
route (`/v1/*` plus an `Authorization` header) and llama-server's own
`--api-key` gates it. Caddy sets no response timeout and no body limit, and
gunicorn already runs `--threads 2`, which puts it on the `gthread` worker whose
arbiter heartbeat is not held up by a slow request — a synchronous AI call is
therefore not on a 30-second clock.

Two settings live in the UI and are easy to get wrong:

- **Model name takes LiteLLM's provider prefix** — `openai/vision`, not
  `vision`. LiteLLM strips it again on the wire, so the router still sees the
  alias. Image import needs the vision model; the other three features are
  text-only and `openai/text` is cheaper for them.
- **PDF import doesn't work against llama-server, on any model.** Tandoor never
  rasterizes: when PIL can't open the upload it posts the bytes as an
  `image_url` part with a `data:application/pdf;base64,` URI, and llama.cpp's
  multimodal path takes `data:image/` only. It comes back as
  `InternalServerError: Invalid url format: data:application/pdf` — unhandled,
  so the operator sees a 500 rather than Tandoor's provider-error message.
  Photograph or screenshot the page and import that.
- **Turn "log credit cost" off.** Tandoor meters every call against a monthly
  credit ceiling, priced from LiteLLM's estimate for the model — which it has no
  price list for when the model is local. The flag gates the whole computation,
  so switching it off retires the ceiling along with the accounting, and the
  space's credit balance never binds. That is why none of the
  `SPACE_AI_CREDITS_*` variables are set.
