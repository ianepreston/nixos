# Local LLM Inference

Two engines serve the fleet, both on NixOS. `modules/system/llama-cpp.nix`
(llama.cpp, CUDA/systemd) runs on amos1, with a typed model schema and preset
renderer under `_llama-cpp/`. terra runs [Basalt](#terra-basalt) instead
(`modules/system/basalt.nix`, #1232). Each is an adapter of one
[inference contract](../../modules/system/_inference/README.md),
`myInference.published` (engine, `evalTargets`, and the operator endpoint:
cache, API URL, credential file and format, configured model names), and
operator tasks read it through `scripts/llm-host-attr.sh`, never private
service settings. Consumers on another host read
[`flake.lib.inferenceFleet`](../../modules/system/_inference/README.md#the-fleet-view),
every publishing host's contract plus its LAN address, instead of
restating a host's address, port or aliases.

## Linux (amos1 llama.cpp)

`llama-server` (llama.cpp's OpenAI-compatible HTTP API) runs on amos1 with the
GPU, wired up by `modules/system/llama-cpp.nix` — a thin wrapper over nixpkgs'
`services.llama-cpp` that adds a CUDA build, a sops-fed API key, and a
source-scoped firewall hole. terra uses Basalt instead (next section). A
llama.cpp host enables inference with one attr set:

```nix
# modules/hosts/amos1.nix
myLlamaCpp = {
  enable = true;
  cudaCapabilities = [ "8.6" ];       # RTX 3070 / Ampere / sm_86
  models = {
    "unsloth/Qwen3.5-9B-GGUF:Q4_K_M" = {
      aliases = [ "text" "vision" ];  # one model, both roles
      ctxSize = 32768;
      cacheTypeK = "q8_0";            # KV cache quantization; f16 is the default
      cacheTypeV = "q8_0";
    };
  };
  port = 8091;                        # loopback; caddy is the only client
  sleepIdleSeconds = 300;
  evaluation.residentBudgetMiB = 7680;
};
```

Two serving hosts run today, and they are not redundant copies of each other:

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
Blackwell-only engine with its own kernels and NVFP4 experts (#1232). On the
RTX 5080 it runs Qwen4-35B-A3B at 21.6k tok/s prefill and 274 tok/s generation
on #518's 16,701-token prompt (198 with its drafter off), against llama.cpp's
~1.7k and 77 with the same model. That is the whole case for a second engine:
it is not a drop-in replacement, and it can't run on amos1 (Basalt builds only
for compute capability 12.0 and 12.1).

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
  A pack absent from the config is reported, never deleted:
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

Basalt's page at `/` is a stats page (no chat UI); web search for agents is
declared through `myPi.mcpServers` / opencode, not a llama.cpp UI preseed.

## Router mode: one model at a time

Clients address roles by alias (`text`, `vision`, `code`). Each engine loads
**one** model at a time and swaps on demand:

- **amos1 (llama.cpp):** `llama-server` runs as a **router** — the process that
  owns the port holds no model itself and spawns a child `llama-server` per
  model on a loopback ephemeral port, picking the child by the `"model"` field
  in the request body (or `?model=` on GET endpoints). `--models-max` is
  pinned to **1**. amos1 declares a single GGUF with both `text` and `vision`
  aliases (~7186 MiB resident against the 7680 MiB budget), so a text request
  followed by an image request does not reload. A swap still happens if a
  second configured model is added later, or if a leftover GGUF in
  `LLAMA_CACHE` is requested (see cache note below).
- **terra (Basalt):** the Basalt router starts one engine process per loaded
  model. `text` and `code` are one entry (aliases.patch), so switching between
  those roles costs nothing; swapping to `vision` costs 4–9 s from NVMe.

Vision is required for Tandoor photo import and paperless document AI; keep
`vision` as a stable alias even when it shares weights with `text` (amos1) or
is a separate pack (terra).

Three consequences worth knowing:

- **The `model` field is mandatory and exact.** llama.cpp's router answers
  `400 model name is missing from the request` without one and `400 model 'x'
  not found` for a name it doesn't have. Don't send a placeholder model name:
  the router rejects it.
- **`aliases` is the stable name to point clients at.** amos1 registers
  `text` and `vision` on one model; terra registers `text`/`code` on Qwen4 and
  `vision` on Gemma 4. Swapping the weights underneath a role is a change to
  `modules/hosts/<host>.nix` and not to every client. The role set is per-host:
  a client asking amos1 for `code` gets `400 model not found`, which is the
  correct answer rather than a silent downgrade.
- **On llama.cpp the cache is a model *source*, not just storage.** The router
  enumerates `LLAMA_CACHE` as well as its preset, so a leftover GGUF from an
  earlier config is still routable — with llama.cpp defaults, since nothing
  sizes it. Pruning is therefore how the served set is kept equal to the
  declared one, not only how disk is reclaimed. Basalt serves only the packs
  its config names; a leftover pack is disk, not a routable model.

Multimodal capability is per-model and does not leak. On llama.cpp, `-hf`
resolves and downloads each repo's `mmproj` projector on its own, and in a
mixed set the text-only model reports `input_modalities: ["text"]` and rejects
an image with `image input is not supported`, while the vision model reports
`["text","image"]` and answers. On Basalt, image input is per entry
(`vision = true` on terra's Gemma pack).

Nothing loads at service start on either engine. On llama.cpp the first
request that names a model pays its load, which for a model not yet on disk is
a multi-GB download inside that request — `task llm:models:fetch HOST=amos1`
does that warm-up deliberately, with a timeout that expects it. On Basalt,
`basalt-packs.service` downloads and verifies every configured pack before
`basalt.service` starts, so the first request pays only the load (4–9 s from
the NVMe).

## The CUDA build is local and unavoidable

Both engines compile locally with CUDA; Basalt's build is in
[terra: Basalt](#terra-basalt). The rest of this section is llama.cpp's.

On Linux, `pkgs.llama-cpp` in this flake is a CPU build — nothing sets
`config.cudaSupport`. The module imports a second nixpkgs instance with CUDA on,
which no binary cache serves (CUDA is unfree), so the first rebuild on a host
compiles llama.cpp from scratch. Budget for it.

That instance is `nixpkgs-unstable`, not the stable channel, on every
llama.cpp host: stable freezes llama.cpp for the release cycle, and a new model
architecture needs a new llama.cpp release. Picking up a release is a scoped
`nixpkgs-unstable` lock bump once `nixos-unstable` carries it (nixpkgs master
follows upstream within a day or two; the channel adds a few more). Each bump
recompiles llama.cpp on every llama.cpp host, and moves every other package the
flake takes from `nixpkgs-unstable` too.

`myLlamaCpp.cudaCapabilities` is what keeps that survivable. Left at the
nixpkgs default it builds kernels for nine architectures (7.5 → 12.1); pinned
to the one the host actually has, the compile drops to roughly a ninth of that
(~10 min on a 16-core Ryzen). Getting the value *wrong* doesn't fail the build
— it fails at runtime with no usable kernels. RTX 5080 is `12.0`, RTX 3070 is
`8.6`. Basalt's `myBasalt.cudaCapability` takes exactly one value, and only
`12.0` or `12.1`.

## Model files are not Nix's problem

Weights are gigabytes and don't belong in the store, on either engine. This
section is llama.cpp's procedure (amos1); Basalt's packs follow under
[Basalt packs](#basalt-packs).

Each `myLlamaCpp.models.<name>` key is passed straight through as
`-hf <repo>:<quant>` and llama-server downloads the weights itself, into
`LLAMA_CACHE`. The module points that at the *state* directory rather than
upstream's `/var/cache/llama-cpp`, so nothing that treats `/var/cache` as
disposable can trigger a multi-GB re-download.

That download happens on first *use*, not first start, and takes as long as it
takes (~9 GB for a 14B at Q4_K_M) with working egress to huggingface.co. Do it
on purpose rather than inside somebody's request:

```sh
task llm:models:fetch HOST=amos1   # one throwaway request per configured model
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
task llm:models HOST=amos1                    # what's cached, what's routable, what's resident
task llm:models:prune HOST=amos1              # dry run: what would go
task llm:models:prune HOST=amos1 APPLY=true   # actually delete
```

Pass `HOST=` on every one of these: without it they default to terra, which
runs Basalt and takes the pack path below.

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

### Basalt packs

On a Basalt host (terra) the same three tasks detect the engine through
`scripts/llm-host-attr.sh <host> engine` and run `scripts/llm-basalt-packs.sh`
instead. Packs are pinned downloads in `/var/lib/basalt/packs`, so there is no
cache to rescan and no router to cross-check:

```sh
task llm:models HOST=terra                    # configured packs, the server's /v1/models listing, the pack directory
task llm:models:fetch HOST=terra              # restart basalt-packs.service: download and verify what is missing
task llm:models:prune HOST=terra              # dry run: unconfigured packs and leftover .part/.bad files
task llm:models:prune HOST=terra APPLY=true   # delete them and their .sha256 markers
```

`fetch` loads nothing: a pack already marked with its pinned sha256 costs a
stat, one present without the marker is hashed once, and a mismatch is moved to
`<pack>.basalt.bad` and downloaded again. `prune` keeps every configured pack
and its in-progress `.part`, and removes the rest; `basalt-packs.service` only
reports unconfigured packs and never deletes them.

`task llm:models*` run on the serving host itself uses local `sudo` instead of
ssh to itself, which would need an unattended FIDO touch. That holds for both
engines.

## Sizing against VRAM

Every model is sized against the *whole* card, not a share of it, because only
one is resident at a time. Weights plus KV cache plus compute buffers have to
fit. On llama.cpp hosts, KV cache is the part that surprises: at f16 a dense
8–14B model is on the order of 140–160 KB/token, so context — not only the
weights — is what runs a card out of memory.

`cacheTypeK` / `cacheTypeV` are the llama.cpp lever. Quantizing the KV cache to
`q8_0` halves its per-token cost (`f16` stays the module default, so a model
opts in). Expect roughly a few percent less generation and prefill throughput
and a smaller quality hit than dropping a weight quant step; check a real task
before going below `q8_0`. Basalt hosts set `kv` on the pack instead (`int8` /
`fp8` on terra today).

Current budgets (details in `modules/hosts/amos1.nix` and
`modules/hosts/terra.nix`):

- **amos1 (`residentBudgetMiB = 7680`).** Qwen3.5-9B at 32768/`q8_0` reads
  ~7186 MiB resident (~490 MiB under budget). The 3070 also runs Jellyfin, but
  almost all playback is stream-copy; treat a rare NVENC/NVDEC collision while
  the model is resident as acceptable failure, not a hard reservation.
  `sleepIdleSeconds = 300` hands VRAM back when idle. Don't raise `ctxSize`
  past what the tier-0 gate still clears under 7680.
- **terra (`residentBudgetMiB = 15360`).** Basalt places as many Qwen4 experts
  on the card as fit beside the KV cache and keeps the rest in pinned RAM;
  Gemma 4 vision sits around 10.6 GiB on the card. `idleUnloadSeconds = 300`
  exits the engine so a game can reclaim that RAM. Don't raise context past
  what clients are configured for (131072) without re-checking card peak.

## Ways past "it doesn't fit" (llama.cpp levers)

The arithmetic above sizes a *dense* model with global attention. Longer
context or a file bigger than the card needs a different lever. These apply to
llama.cpp hosts (amos1 and any future CUDA llama.cpp peer); Basalt
places experts itself and does not take `-ncmoe`.

**Sliding-window attention makes long context nearly free — gpt-oss-20b.**
Alternating layers cap their cache at a 128-token window rather than growing it
with the prompt. Naive bytes-per-token arithmetic predicts ~3.1 GB of KV at
131072; measured, KV *and* compute buffers together come to ~1254 MiB on top of
12.1 GB of weights — 13352 MiB resident in all, for 1.5 GB of host RAM. MXFP4
weights and ~3.6B active parameters of 20B do the rest. f16 KV at that context
still OOMs, so `q8_0` is a prerequisite here and not a tuning choice.

**`nCpuMoeLayers` puts a model bigger than the card on the card — MoE GGUFs.**
When weights exceed VRAM, `-ngl` is the wrong tool: dropping whole layers to
the CPU drags their KV cache off the card with them. `-ncmoe N` splits it the
other way — attention and the entire KV cache stay on the GPU while the first N
layers' *expert* FFN weights live in host RAM. An MoE activates a small fraction
of its parameters per token, so the PCIe traffic is far smaller than the
resident size implies. Example numbers from a 30B MoE at 131072 on a 16 GB
card:

| MoE 30B @ 131072 on 16 GB | VRAM | host RAM | prefill | generation |
| --- | --- | --- | --- | --- |
| `nCpuMoeLayers = 30` | 15655 MiB | 11.0 GB | 1282.8 tok/s | 37.0 tok/s |
| **`nCpuMoeLayers = 40`** | **12391 MiB** | **14.3 GB** | **1033.5 tok/s** | **30.0 tok/s** |

Increasing `N` moves more experts into host RAM and cuts throughput. Prefer
the *smallest* `N` that still leaves enough VRAM headroom under the router:
~650 MiB on a card that also runs a desktop session is not enough (here 40
measured ~10846 MiB resident; 30 was faster but too tight).

The host-RAM column needs reading carefully. Of that 14.3 GB of RSS, 13.6 GB is
`RssFile`: the offloaded experts are an mmap of the GGUF, so the kernel accounts
them as reclaimable page cache and `free` still reports plenty available. Only
~0.5 GB is anonymous. Reclaiming those pages means re-reading experts from NVMe
per token, and the throughput above assumes they stay resident.
`sleepIdleSeconds` hands back VRAM, not this file-backed RSS.

A model's native max context may still not fit at any offload level if compute
buffers fail to allocate first.

**A dense model has only `nGpuLayers`.** No experts means no `-ncmoe`, so the
one lever left is whole layers to the CPU. Hybrid-attention dense models make
that cheaper — only some layers hold a growing KV cache — but expect a large
speed hit. Pick the largest `nGpuLayers` that still allocates at the target
context.

**A file twice the card can still be cheap — large MoE GGUFs.** `nCpuMoeLayers`
moves routed experts per layer while attention/KV stay on GPU. Sparse n-gram
embeddings that stay in host memory add little resident pressure. Don't assume
a vision projector "costs its file size": encoding the first image can need
extra cuBLAS workspace (`mtmd_batch_encode`) and force a higher `ncmoe` — or
set `mmproj = false` when the entry is text/code only.

**Idle sleep vs eviction.** On llama.cpp hosts, `sleepIdleSeconds` drops a
child from full residency after the idle window (`/health` keeps answering and
does not reset the timer). On terra, Basalt's `idleUnloadSeconds` exits the
engine so pinned expert RAM returns to the desktop. Both are separate from
one-model-at-a-time swap: a sleeping/loaded model still occupies the single
slot, so asking for a different model unloads it rather than waiting for wake.

## The model cache under impermanence

Servers run impermanence, so llama-server's downloaded GGUFs would be wiped on
every reboot without a preservation entry — several GB of re-download per boot.
The llama.cpp adapter (`modules/system/_llama-cpp/nixos.nix`) preserves
`/var/lib/private/llama-cpp` through `myAppState` with `backup = false`: the declaration renders the preservation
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
Rather than replicate that stack onto a desktop, the servers proxy to it.
Every LLM front door comes from the gateway, `modules/apps/llm-gateway.nix`: a
server lists the inference hosts it fronts in `myLlmGateway.backends`, and for
each the gateway generates the `myAuthentik.forwardAuthApps` route, its bearer
handling and the homepage tile from the host's `flake.lib.inferenceFleet`
entry, plus a `myLlmMetrics.endpoints` entry for each backend the server polls
([Metrics polling](#metrics-polling)). Never hand-write a `forwardAuthApps`
entry for an inference backend; add the host to `backends`.

| | backend on this server | another host |
| --- | --- | --- |
| Route | `llm.<serverDomain>` | `llm-<host>.<serverDomain>` |
| Upstream | `localhost:<operator.port>` | `<lanAddress>:<operator.port>` |
| Metrics endpoint (`llama_server` label) | `local` | `<host>` |

amos1 sets `[ "amos1" "terra" ]` and hpp-1 `[ "terra" ]`, so terra answers on
both `llm-terra.dnix.ipreston.net` and `llm-terra.amos.ipreston.net`; TLS
terminates on each server's existing wildcard cert. Each backend keeps its own
route: hosts serve the same alias names with different models and context, so
the gateway never merges them. Consumers read `myLlmGateway.routes.<host>`
(route name, host name, `/v1` URL, aliases with their context) and
`myLlmGateway.credential` (the key's env var name, sops file and key, which
the consumer declares its `sops.secrets` entry from) instead of retyping
either. Which backend a consumer uses stays an explicit choice in that
consumer, by backend host name:

- A server app on a host with the gateway reads its own
  `config.myLlmGateway`, as Tandoor's allowlist does.
- The workstations' agents (`vibes.nix`), the coding sandbox's `llm` secret
  and `task llm:agent-eval` read the workstation gateway,
  `inputs.self.lib.workstationLlmGateway` (`nix eval --json
  .#lib.workstationLlmGateway` in a task): one server, chosen once, with its
  routes and credential
  ([contract](../../modules/system/_inference/README.md#the-workstation-gateway)).
  It selects the server; the backend is still the consumer's choice.
- A server app using another host's gateway names that server explicitly and
  reads `inputs.self.nixosConfigurations.<server>.config.myLlmGateway`, as
  paperless-ngx's vision OCR does with amos1's route from both servers.
- A client that bypasses the gateway to call a backend directly reads the
  backend's `flake.lib.inferenceFleet` entry (`lanAddress`, `operator.port`,
  `evalTargets.targets.<alias>.contextTokens`), as paperless-ngx's
  classification call to terra does.

What follows from proxying to another host:

- **Plaintext LAN hop.** The upstream is the backend's `lanAddress` over plain
  HTTP, so the backend must have its own auth on every bypassed path; both
  engines do.
- **The address has to be pinned.** `terra.ipreston.net` is registered by the
  router from terra's DHCP lease, so terra needs a DHCP reservation (one is in
  place) or the route drifts. terra is also a desktop that gets powered off; the
  route 502s while it's down, which is expected rather than a fault.
- **The backend's key rules come from its engine.** The published contract's
  `acceptsMultipleKeys` decides them. llama-server takes a key list including
  the coding sandbox's, so its route only requires an `Authorization` header.
  Basalt takes exactly one API key, so the `llm-terra` route checks the coding
  sandbox's key itself and forwards the primary one
  ([terra: Basalt](#terra-basalt)). Basalt keys `/v1/models` as llama-server
  does, and its `/` is a stats page rather than a chat UI, so the bypass
  below applies to it unchanged.

### Metrics polling

Exactly one server polls each backend's metrics (`llama-metrics`,
`modules/apps/llm-metrics.nix`). Its back-off treats any read of an awake
llama.cpp child as traffic and re-reads a backed-off child once it has stayed
`loaded` for `sleepIdleSeconds` + 90 s, so a second collector's reads would
keep the child awake for the first. Ownership is declared per server in
`myLlmGateway.pollMetrics`, a subset of its `backends`:

| Server | Fronts (`backends`) | Polls (`pollMetrics`) |
| --- | --- | --- |
| amos1 (prod) | `amos1`, `terra` | `amos1`, `terra` |
| hpp-1 (dev) | `terra` | nothing |

- **The default is the server's own backend only.** Fronting another host's
  backend adds no poller; list the host in `pollMetrics` on the one server
  that should own it. An assertion in the gateway fails evaluation when two
  configurations in `nixosConfigurations` poll the same backend.
- **hpp-1 runs no LLM poller.** It has no `llama-metrics` collector and no
  `LlamaMetricsStale` rule, so nothing on hpp-1 measures a backend. Its Grafana
  LLM dashboard shows earlier samples within retention, and the frozen values
  of a leftover `llama.prom` until that file is cleared (next bullet); neither
  reflects current usage. Read terra's and amos1's on amos1's dashboard. To
  validate a collector change on hpp-1, move the backend's entry from amos1's
  `pollMetrics` to hpp-1's in the same change rather than adding it, which the
  assertion enforces.
- **Turning polling off leaves the last `llama.prom`.** node_exporter keeps
  publishing its frozen values until the file goes. It lives in
  `/var/lib/node-exporter-textfile-collector` on the rolled-back root, so the
  next boot removes it; delete it by hand to drop the series sooner.

## Why the `/v1/*` bypass is conditional

The gateway generates this shape for every route; the full rationale sits in
the header of `modules/apps/llm-gateway.nix`.

OpenAI-compatible clients send a bearer token and can't follow an authentik
login redirect, so the API paths bypass forward-auth and are gated by the
server's own API key instead (llama-server's `--api-key`, Basalt's
`--api-key-file`) — the same "app has its own key auth on this sub-path"
pattern as radarr's `/api/*`. The web UI behaviour below is llama-server's.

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

Don't use a plain path-only bypass for `/v1/*`: without the header condition,
unauthenticated requests reach llama-server. llama.cpp keys `/v1/models` when
`--api-key` is set (`/v1/health` stays public; #1185), so anything polling the
model list, such as `llama-metrics`, must send the key. In router mode
`/v1/models` enumerates every model the router knows *and* each one's full
child argv and rendered preset — store path, context size, cache types. The
API key is not among them: llama.cpp strips `LLAMA_API_KEY` from the preset
before rendering a child's argv, and the child picks it up from the inherited
environment instead. That is a fingerprinting leak rather than a credential
one; the header condition keeps it off the public hostname.

Neither engine takes the key on its command line, because `/proc/*/cmdline`
and `/nix/store` are both world-readable: llama-server gets it from sops via
`LLAMA_API_KEY` in an `EnvironmentFile`, and Basalt reads the sops secret file
by path (`--api-key-file`). It lives in `llm.yaml` rather than a per-host file
because terra and both servers need it, and `llm.yaml` lists exactly the hosts
that read the fleet's LLM key.

## Evaluating a model

Model selection is decided per alias on one host. The published contract eval
tooling reads (`myInference.published.evalTargets`), the private fixtures layout and the
design rationale are in the
[`_llama-cpp` README](../../modules/system/_llama-cpp/README.md#evaluation-555);
how Basalt fills the same contract is in the
[`_basalt` README](../../modules/system/_basalt/README.md#the-published-contract).
The end-to-end candidate workflow, including the privacy rule for fixture
material and the per-engine peer and stop rules, is the
[`llm-eval` skill](../../skills/llm-eval/SKILL.md).

Every task below defaults to `HOST=terra`, which serves through Basalt; amos1
serves through llama.cpp. `scripts/llm-host-attr.sh <host> engine` prints which
engine a host runs. The tasks each take one host and one router name: a
`/v1/models` id, an alias, or the configured model name (a `myLlamaCpp.models`
name, `UD-` prefix included, or a `myBasalt.models` pack name):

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
  - `vram`: the process serving the model (its llama-server child, or
    Basalt's running engine process), measured with `nvidia-smi` after
    the long request, against `residentBudgetMiB`.
    It fails if the model is served at a smaller context than the
    target, because the KV cache it would need wasn't allocated.

  Every probe is synthetic, so the table it prints can go straight
  into an issue. It needs no fixtures and exits non-zero on any failure.
- **`task llm:eval HOST=<host> MODEL=<router name> TRIALS=3 [ALIAS=…] [FEATURE=…] [REQUEST_EXTRA='<JSON object>']`**
  is tier 1. It replays the private fixtures and writes scored results
  into the fixtures repo's `results/`. `ALIAS` limits the run to cases
  whose `meta.toml` targets that alias. Per-case spread is about ±3
  checks out of 40, so `TRIALS=3` is the minimum for a comparison.
  `REQUEST_EXTRA` replaces matching top-level fields of each captured request;
  nested objects are replaced whole. The harness rejects overrides of `model`,
  `stream` and `cache_prompt`, which it controls. Invalid JSON and non-objects
  fail before any API request. Unset or `{}` preserves the default replay.
  For a thinking-off replay, run a separate evaluation beside the default one:

  ```sh
  task llm:eval HOST=<host> MODEL=<router name> ALIAS=<alias> TRIALS=3 REQUEST_EXTRA='{"chat_template_kwargs":{"enable_thinking":false}}'
  ```

  To score thinking explicitly on, use the same command with `true`. These
  kwargs send no `reasoning_effort`, avoiding templates that reject it with
  thinking off. Nonempty extras are saved as `request_extra` in `run.json`
  and add a stable settings hash to the run directory name, so default and
  thinking-off runs started in the same minute use different directories.
- **`task llm:eval:compare RUNS="<run dir> …" [PUBLIC=true]`** renders
  runs side by side. Without `PUBLIC=true` the output is private: its
  failed-check labels (`tags:must:<name>`) carry expected values.
  `PUBLIC=true` reduces them to field and rule kind.
  Each run's header includes `request_extra` (also for saved runs); settings
  hashes in the labels distinguish runs of the same model.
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
    the only internal destination is `HOST`'s server, through the
    workstation gateway's route for `HOST` (`.#lib.workstationLlmGateway`;
    with amos1 selected, `llm-terra.amos.ipreston.net` for terra) with the
    sandbox's own key, `llm/sandbox_api_key`, from the sandbox's
    `llm` session secret. Revoking that key never touches the fleet's key.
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
    map, and the run warns when one applies. Basalt maps efforts itself, so
    a Basalt host publishes no maps.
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

The tiers above go through the host's own server. A different inference
engine, such as Strata (#853), runs as its own server outside the host's
configured engine. To compare it with the incumbent on equal terms, use
`task llm:bench`. It runs on the serving host itself, because it reads `/proc`
and `nvidia-smi` for the server's process tree. Without `ENDPOINT` it targets
this host's own server on loopback (the port and key from
`myInference.published`, so llama-server on amos1 and Basalt on terra). With
`ENDPOINT` it targets the other server. Every prompt is synthetic filler, so
its tables can be pasted into an issue. A failed request, a VRAM call that
didn't run, or a server that never came up all give a non-zero exit.

- **`speed`**: prefill and decode tok/s on a fixed-size prompt. The default
  is 16,701 tokens, the size #518 measured, with 128 generated tokens. The
  prompt is calibrated against the server's own tokenizer. Each request
  starts with a unique nonce, so a prefix-cache hit can't fake the prefill.
  #518's exact prompt wasn't kept, so re-measure the incumbent with
  this command rather than comparing against the old table.
- **`load`**: seconds from the server process starting until `/health`
  returns 200. Start the server, then run this right away. llama.cpp's
  router answers `/health` before any model is loaded, so this measures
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
# on amos1: the llama.cpp router's `text`, counting its per-model children
task llm:bench -- speed --model text --process 'llama-server.*--models-preset' --label 'router text'
ENDPOINT=http://127.0.0.1:8090 task llm:bench -- speed --process 'serve/server.py' --label 'strata Q2_0'
ENDPOINT=http://127.0.0.1:8090 task llm:bench -- vram --reserve-mib 6144 --during-decode --process 'serve/server.py'
task llm:bench -- watch --duration 1200 --process 'serve/server.py' --label 'game + strata'
```

`speed` reads llama.cpp-style response `timings`, which the bench is written
against for llama-server, its router and Strata. Nothing here establishes that
Basalt's responses carry them, so there is no Basalt `speed` baseline command;
a response without them leaves the tok/s columns empty rather than inferred.
`watch` reads only memory, so it can measure Basalt on terra. Name the server
by PID rather than `--process`: `basalt.service` starts `bin/basalt serve`,
but the launcher hands over to its Python server, so the running command line
isn't `basalt serve`. systemd tracks the unit's main PID through that:

```sh
task llm:bench -- watch --duration 1200 --pid "$(systemctl show -p MainPID --value basalt.service)" --label 'game + basalt'
```

`MainPID` is `0` while the unit is stopped, so start it first. The bench
counts every process whose parent chain leads back to that PID, so the engine
process the server starts for a loaded model is included.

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
extensible JSON metadata for each API's compatibility flags. An entry with no
`baseUrl` sets only the credential of one of pi's built-in providers, which
keeps its own URL, API and model catalog. Duplicate model IDs within a
provider fail evaluation. Credentials are runtime references, never token
values embedded in Nix.

`vibes` imports this module and contributes the Linux inference providers;
`work` imports it directly without a local provider. Internal work endpoints,
model lists and OAuth helper commands live in the private `nix-secrets` work
Home Manager module, which contributes to the same option.
Each enabled host gets one Nix-managed pi installation, without pulling the
rest of `vibes` into the Mac.

On the same sops-enabled NixOS homes, `vibes` also declares the hosted
OpenCode Go subscription for pi and OpenCode. Both ship it as the built-in
provider `opencode-go`, so only its credential is declared:
`opencode-go/api_key` in nix-secrets' `sops/llm.yaml`, installed at
`~/.config/sops-nix/secrets/opencode-go-api-key` and referenced as
`!cat <path>` (pi) and `{file:<path>}` (OpenCode). The model list comes from
each agent's built-in catalog (pi's CLI lists every Go model), and no Go
model is a default. Leave `myPi.providers.opencode-go.models` empty: a
declared model replaces pi's built-in model of the same id and loses its
limits, thinking and cost data. In Omnigent, use the Go models through
OpenCode: they are chosen after the session starts (there is no pre-launch
picker). Omnigent's pi picker omits the Go models until
[omnigent#19094](https://github.com/omnigent-ai/omnigent/issues/19094) is
fixed. A credential stored earlier by `/login` (pi) or `/connect` (OpenCode)
may shadow the declared key; log out of the provider to use the sops-managed
one. Coding sandboxes get their own key through the `opencode`
[session secret](../coding-sandbox.md#session-secrets).

The servers poll the same key's quota: the **OpenCode Go and Claude** Grafana
dashboard shows each usage window, the effective cost of each Go model as a
share of the allowance, and capability against that cost.
`OpenCodeGoWeeklyHigh` and `OpenCodeGoRateLimited` alert before a window runs
out. The collector is `modules/apps/opencode-go-metrics.nix`. Its hand-kept
capability data and how to refresh it are in
[`modules/apps/_opencode-go-metrics/README.md`](../../modules/apps/_opencode-go-metrics/README.md).

The same dashboard shows Claude subscription usage: Claude Code's status line
on terra (`modules/programs/_vibes/claude-statusline.sh`) writes its five-hour
and seven-day windows to `/var/lib/claude-usage/claude-usage.prom`, the
servers scrape them from terra's node_exporter, and `ClaudeUsageWeeklyHigh`
alerts while the seven-day window is at or above 80% before its reset.
Terra's half of the module is `modules/apps/claude-usage.nix`; while terra is
asleep or unreachable the panels keep the last reported values (up to 7 days
for the usage windows and 45 days for data age), and data age grows rather
than firing an alert. It also grows while Claude Code reports the same
percentages.

On first activation of a Nix-managed `models.json`, Home Manager backs up any
existing regular file with the configured `.hm-backup` extension. Confirm the
Nix providers cover what you need before relying on the backup. After a
successful rebuild, ensure no earlier PATH entry shadows Nix's `pi`
(e.g. a leftover global npm install of `@earendil-works/pi-coding-agent`):

```sh
command -v pi
pi --version
# if needed: npm uninstall --global @earendil-works/pi-coding-agent && rehash
```

Use plain `pi` for the combined configuration. `ug pi` uses its own agent
directory and generated provider overlay; it remains a separate launch mode.

`modules/programs/opencode.nix` owns OpenCode's Nix package (pinned
`nixpkgs-unstable`) and the single global `~/.config/opencode/opencode.json`
writer, the same way. Enable it with `myOpenCode.enable = true`; contribute
providers through `myOpenCode.providers` and other global settings (default
model, search provider) through `myOpenCode.settings`, both in OpenCode's own
schema with credentials as `{file:...}`/`{env:...}` references. Set
`myOpenCode.npmRegistry` to wrap the CLI with `NPM_CONFIG_REGISTRY` for
OpenCode's runtime plugin and package installs without changing the user's npm
config. OpenCode substitutes config credential references when it loads the
config and has no per-request credential command like pi's `!cmd`, so a
renewable work token must be refreshed outside OpenCode into the referenced
file or variable; the `opencode.nix` header says what that leaves unverified.
With no contributions it installs only the CLI and leaves
`~/.config/opencode` alone.
Settings are owned where they are declared:

| setting | owner |
| --- | --- |
| package | `myOpenCode.package` in `opencode.nix` (`vibes` publishes it as `myVibes.agentPackages.opencode`) |
| runtime npm registry | `myOpenCode.npmRegistry` in `opencode.nix` |
| personal fleet providers, `terra/code` default model, Exa search | `vibes` |
| work providers and their authentication helpers | the private `nix-secrets` work Home Manager module |

`work` imports `opencode` directly and gets none of the personal settings.
Once anything contributes, `opencode.json` is a read-only symlink. OpenCode
loads it and then a user-owned `opencode.jsonc` from the same directory, and
writes global config changes to the last of the two that exists, so keep an
`opencode.jsonc` there for settings you change from inside OpenCode. After
activation, check that no earlier PATH entry (such as a global npm
`opencode-ai`) shadows Nix's `opencode`:

```sh
type -a opencode
opencode --version
```

`modules/programs/vibes.nix` also carries Claude Code and enables
[opencode](https://github.com/sst/opencode). Its pi and opencode providers can
both drive the fleet's GPUs:

| agent | config file | credential form |
| --- | --- | --- |
| pi | `~/.pi/agent/models.json` | `!cat <path>` |
| opencode | `~/.config/opencode/opencode.json` | `{file:<path>}` |

Both get one provider per host in
[`flake.lib.inferenceFleet`](../../modules/system/_inference/README.md#the-fleet-view)
and one model per alias that host publishes (today `text` and `vision` on
`amos1`, plus `code` on `terra`), generated from the published contract rather
than written per host. The contract supplies each alias's context window
(`contextTokens`), input modalities and pi thinking map, and the provider
label comes from the published engine (`llama.cpp (amos1)`,
`Basalt (terra)`). Only client policy stays in the module: `modelPolicy`, keyed
`<host>.<alias>`, holds the picker label and output budget, and evaluation
fails if an entry names an alias the fleet does not publish. An alias without
an entry still appears, labelled by its incumbent model. The two agents
disagree about nearly every field name (`contextWindow` vs `limit.context`,
`input` vs `modalities.input`) but not about the facts.

On NixOS homes that render the local providers, opencode defaults to
`terra/code` because Omnigent has no pre-session opencode model picker; revisit
this default when
[upstream #9392](https://github.com/omnigent-ai/omnigent/issues/9392) is resolved.
pi pins no default model. Hosted providers are declared without a default,
so sessions choose them in an agent picker that lists them; Omnigent's pi
picker omits the OpenCode Go models until
[omnigent#19094](https://github.com/omnigent-ai/omnigent/issues/19094) is
fixed.

Both use the flake's pinned `nixpkgs-unstable` packages, served by
`cache.nixos.org`. pi's community flake would add transitive inputs and a
separate update cadence for features this setup does not need.

Five things make this work, none of which needed a server-side change:

- **The model ids are the servers' `aliases`, not GGUF or pack names.**
  `text`, `code` and `vision` survive swapping the weights underneath; the
  `<repo>:<quant>` and pack names would not. That is what makes #518's open question —
  which model actually writes better patches — a picker entry rather than a
  rebuild.
- **Tool calling is already on.** On amos1, llama.cpp rejects a `tools`
  param without `--jinja` — but `--jinja` defaults to *enabled* in b9190, so
  `myLlamaCpp` inherits it. On terra, Basalt applies each model's chat template
  itself and its config has no tool-calling switch. The tier-0 `tool-call` and
  `tool-round-trip` gates check the path on each host's aliases.
- **No OpenAI-compat shims on llama.cpp.** llama-server accepts the
  `developer` role and takes `reasoning_effort` — ignoring it for Qwen3 rather
  than 400ing, and honouring it for gpt-oss — so pi's `compat` escape hatches
  stay unset and opencode's stock `@ai-sdk/openai-compatible` needs nothing
  beyond a URL and a key. Basalt maps every `reasoning_effort` onto what each
  template accepts (see [terra: Basalt](#terra-basalt)), so it publishes no
  thinking maps either.
- **opencode's ai-sdk provider is bundled, not fetched.** Naming an `npm`
  package in a provider block normally implies a runtime install; this one ships
  inside the binary, so the config works on a host that has never reached the
  npm registry.
- **The key is read at request time, not baked in.** Both configs land in
  `/nix/store` and are world-readable, so each references a home-manager sops
  secret by path — the same `llm.yaml` key both engines enforce. Rotation
  needs no rebuild.

Thinking is always on, and the lever differs per model. On llama.cpp, the
Qwen3 models are hybrid-thinking and `reasoning_effort` doesn't gate them, so pi's
`--thinking off` can't suppress the `<think>` pass;
`chat_template_kwargs.enable_thinking = false` does, via a model's
`samplingParams` (pi) or `options` (opencode). gpt-oss reasons through the
harmony format instead, where `reasoning_effort` *is* a real knob
(low/medium/high, default medium). Both are left unset — reasoning earns its
tokens for agentic work — and are worth reaching for only if a small-context
model is burning its window on preamble. On Basalt, a request that names no
effort gets the template's default; Gemma 4 (`vision` on terra) thinks by
default.

Both providers point at the workstation gateway's caddy, including on terra
itself, so terra's own requests loop out to that server and back rather than
hitting its loopback port. That buys one identical file on every host in
exchange for a hop on a wired segment. A provider's base URL is the `url` the
gateway publishes for its host
([workstation gateway](../../modules/system/_inference/README.md#the-workstation-gateway)).
`terra` 502s whenever that desktop is off; pick an `amos1` model instead.

Two things stay unmanaged on purpose. pi's `settings.json` is written by pi
itself (`/model` Ctrl+S, `pi install`), so it is left alone. `models.json` and
`mcp.json` are the read-only halves and the only ones symlinked, so
`pi mcp add` and the `/mcp` exposure toggles can't save (declare servers
through `myPi.mcpServers` instead). opencode has no such split:
providers share `opencode.json` with everything else, so managing providers
means managing the file, and the cost is that OpenCode can't write global
changes such as `opencode plugin --global` into it (declare them through
`myOpenCode.settings` instead). Project-local `opencode.json` still layers on top, and
`opencode auth login` keeps credentials in OpenCode's own writable state.

penguin is the exception to all of it. It is a standalone home-manager config
with no sops, so it gets both agents with no local-inference providers rather
than entries pointing at a key file that will never exist. It still gets web
search (below), because that needs no key.

## Web search

The llama.cpp web UI, pi and opencode can search the web mid-conversation
through keyless hosted MCP servers: [Exa](https://exa.ai) at
`https://mcp.exa.ai/mcp` and [Parallel](https://parallel.ai) at
`https://search.parallel.ai/mcp`. There is no API key, no sops secret, and
nothing self-hosted. #515 has the provider survey. Don't add self-hosted SearXNG: from a single IP it gets reliable answers from
DuckDuckGo and not much else, and unreliable search hurts a model more than a
person.

| client | how it's wired | where |
| --- | --- | --- |
| pi | both servers, `direct` exposure, Parallel's `send_feedback` hidden | `myPi.mcpServers` in `modules/programs/vibes.nix` |
| opencode | built-in `websearch` tool, `exa` provider | `myOpenCode.settings` in `modules/programs/vibes.nix` |

### The web UI

terra serves through Basalt: a stats page, not a chat UI. amos1 still runs
llama-server's web UI; it is not preseeded with MCP servers — add Exa or
Parallel from the UI's recommended cards if you want them in the browser.
The browser talks to those MCP servers directly (both send
`Access-Control-Allow-Origin: *` and allow the MCP headers in preflight).

Keep `--ui-mcp-proxy` **off**: its `/cors-proxy` endpoint proxies arbitrary
URLs from the host, which on a LAN port is an SSRF primitive gated only by
the API key. Also leave these off:

- `--mcp-servers-config` — runs MCP servers *server-side* as stdio children;
  experimental, exposes tools to every API-key holder through `/tools`, and
  narrows `--cors-origins` to localhost.
- `--tools` — a local coding toolset (`exec_shell_command`, `write_file`, …).
  Never pair it with a search tool: search results are attacker-controlled
  text, and the two together are remote code execution on the host.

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

Prefer `text` / `code` for search-heavy chats. Small or vision-first aliases
may answer from priors instead of searching, or burn context on tool output.
gpt-oss-family models sometimes leak harmony citation tokens (`【…】`) into the
text when they search.

Result size is the one difference between the providers that matters:

| provider | text per search | prompt tokens per search |
| --- | --- | --- |
| Exa | ~3–8k chars | ~2.5k |
| Parallel | ~19–28k chars | ~11k |

amos1's 32768-token window fits a handful of Parallel searches or many Exa
ones; terra's 131072-token aliases rarely care. If a small model runs out of
context mid-search, disable Parallel for that chat.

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

Its value is the host's own gateway routes, `myLlmGateway.routes`, so hpp-1
allows terra's route, amos1 allows its own and terra's, and a host without
the gateway (tests-server) gets an empty string and no AI. Both the slashed and unslashed spelling of each
base URL are listed, because the check is an exact string match against a
field a human types and LiteLLM treats the two identically.

Nothing else in the stack needed changing. Tandoor sends the provider's API key
as a bearer token, so the request lands on the `@bypass_auth` branch of the
route (`/v1/*` plus an `Authorization` header) and the key gates it: amos1's
llama-server checks it itself, and the `llm-terra` route checks it before
Basalt. Caddy sets no response timeout and no body limit, and
gunicorn already runs `--threads 2`, which puts it on the `gthread` worker whose
arbiter heartbeat is not held up by a slow request — a synchronous AI call is
therefore not on a 30-second clock.

Two settings live in the UI and are easy to get wrong:

- **Model name takes LiteLLM's provider prefix** — `openai/vision`, not
  `vision`. LiteLLM strips it again on the wire, so the server still sees the
  alias. Image import needs the vision model; the other three features are
  text-only and `openai/text` is cheaper for them.
- **PDF import doesn't work against amos1's llama-server, on any model.**
  Tandoor never rasterizes: when PIL can't open the upload it posts the bytes as an
  `image_url` part with a `data:application/pdf;base64,` URI, and llama.cpp's
  multimodal path takes `data:image/` only. It comes back as
  `InternalServerError: Invalid url format: data:application/pdf` — unhandled,
  so the operator sees a 500 rather than Tandoor's provider-error message.
  Photograph or screenshot the page and import that. PDF import against
  terra's Basalt is untested; the same workaround applies.
- **Turn "log credit cost" off.** Tandoor meters every call against a monthly
  credit ceiling, priced from LiteLLM's estimate for the model — which it has no
  price list for when the model is local. The flag gates the whole computation,
  so switching it off retires the ceiling along with the accounting, and the
  space's credit balance never binds. That is why none of the
  `SPACE_AI_CREDITS_*` variables are set.
