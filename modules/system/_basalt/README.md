# Basalt inference

Runs [Basalt](https://github.com/jesdga95/basalt), a Blackwell-only
inference server, as terra's local LLM engine (#1232). The case for it, the
measurements and the operator procedures (packs, memory, keys) are in the
runbook's [terra: Basalt](../../../docs/runbooks/local-llm.md#terra-basalt)
section. This file covers the wiring in `nixos.nix` that looks odd without
that context.

Like `myLlamaCpp`, it is daemon-only: the HTTPS/authentik front door is the
`llm-terra` route the servers' LLM gateway generates
(`modules/apps/llm-gateway.nix`). The adapter publishes
`acceptsMultipleKeys = false`, which is what makes that route check the
coding sandbox's key itself. It also owns its `myAppState` entry
(`/var/lib/basalt`, preserve-only), inert on a host without the server
profile's `myAppState`.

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
  secret). The published contract names that same file, as `raw`, for
  `task llm:*`.
- **No `allowed-host`.** Basalt refuses unknown `Host` names only when it
  runs without an API key (the key already defeats a rebinding page), and
  this module always passes one, so the servers' vhost names and terra's
  DHCP name all get through without a list. Checked on terra: a request
  with `Host: evil.example` and the key gets a 200.
- **`LimitMEMLOCK = infinity`** states the truth rather than limiting
  anything: the CUDA driver holds the page lock on the engine's pinned
  expert memory, so the limit doesn't apply to it.

## The published contract

This module is the Basalt adapter of the engine-neutral
[inference contract](../_inference/README.md): when enabled it publishes
`myInference.published` with `engine = "basalt"`, the pack directory as the
cache, and the server's own key file. Consumers on other hosts read it
through the [fleet view](../_inference/README.md#the-fleet-view), never this
module's options.

`evalTargets` keeps `engine = "basalt"` inside the export as well, and its
llama.cpp-shaped sizing fields are mapped here (Basalt's 8-bit KV formats as
`q8_0`, no layer offload), so the radar's fit arithmetic stays meaningful
for a GGUF candidate it is comparing.
