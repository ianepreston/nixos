# Basalt inference

Runs [Basalt](https://github.com/jesdga95/basalt), a Blackwell-only
inference server, as terra's local LLM engine (#1232). The case for it, the
measurements and the operator procedures (packs, memory, keys) are in the
runbook's [terra: Basalt](../../../docs/runbooks/local-llm.md#terra-basalt)
section. This file covers the wiring in `nixos.nix` that looks odd without
that context.

Like `myLlamaCpp`, it is daemon-only: the HTTPS/authentik front door is the
`llm-terra` route on the servers (`modules/apps/llm-terra.nix`).

## The package

`package.nix` builds the pinned commit with nixpkgs-unstable's CUDA 13 for
exactly one compute capability and exactly the architectures the host's
`models` name (`-DBASALT_MODELS`). The build writes its executables into the
source tree's `bin/` and has no install rules, and `basalt serve` finds the
Python server and the expert profiles relative to the executable
(`install_root()` is the directory above `bin/`), so the install copies
`bin/`, `serve/`, `tools/` and `data/` side by side. The server's Python
dependencies come from nixpkgs, passed with `--python`.

`aliases.patch` lets one entry answer to several names: an alias of
`a,b,c` lists `a` as the model's `id`, reports `b` and `c` as `aliases`,
and routes all three. Upstream takes one alias per entry, and two entries for
the same pack restart the engine on every switch between them, which would
put a 4–9 s swap (and a lost prompt cache) between `text` and `code`. The
patch carries its own test (`serve/tests/test_model_name.py`,
`SeveralNames`); drop it if upstream gains multiple aliases.

## The service

- **Two units.** `basalt-packs.service` (oneshot, `RemainAfterExit`)
  downloads and verifies the packs from `fetch-packs.sh`'s manifest;
  `basalt.service` requires it. A failed or partial download keeps the
  server down rather than letting it start with a missing pack.
- **A static `basalt` user**, not `DynamicUser`: two units share the pack
  directory, and its files are tens of GB.
- **`lazy`** in the server config, so the process starts with no model
  loaded, and `idle-unload` on every entry, so it returns to that state.
  `KillMode = control-group` because an unload ends the engine child, not
  the server, and stopping the unit must end both.
- **`totals-file`** points into the state directory. Its default sits next
  to the config, which is in the store.
- **The API key** is the fleet's `llama-cpp/api_key`, read by
  `--api-key-file` from the sops secret directly (so `restartUnits` is on the
  secret). A second, env-format copy (`basalt-operator.env`) exists only so
  `task llm:*` reads `LLAMA_API_KEY=` from the operator contract the same way
  on both engines.
- **No `allowed-host`.** Basalt refuses unknown `Host` names only when it
  runs without an API key (the key already defeats a rebinding page), and
  this module always passes one, so the servers' vhost names and terra's
  DHCP name all get through without a list. Checked on terra: a request
  with `Host: evil.example` and the key gets a 200.
- **`LimitMEMLOCK = infinity`** states the truth rather than limiting
  anything: the CUDA driver holds the page lock on the engine's pinned
  expert memory, so the limit doesn't apply to it.

## The published contract

`myBasalt.operator` and `myBasalt.evalTargets` carry the keys
`myLlamaCpp`'s do, plus `evalTargets.engine = "basalt"`, because
`scripts/llm-host-attr.sh` and the llm-radar flake check read whichever
surface a host enables. That parallel surface is today's interface, not the
pattern to copy for another engine: the engine-neutral pieces (eval target
type, the export skeleton, `allowedClients` and its firewall rules, the
model and eval-target assertions) live once in `../_inference/common.nix`,
and this module supplies only Basalt's sizing and name rules. A single
published contract both adapters write, with the flake check that proves
they publish the same keys and the move of `llm-host-attr.sh` and the radar
onto it, is #1289.

The llama.cpp-shaped sizing fields are mapped (Basalt's 8-bit KV formats as
`q8_0`, no layer offload), so the radar's fit arithmetic stays meaningful
for a GGUF candidate it is comparing.
