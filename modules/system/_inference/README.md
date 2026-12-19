# The inference contract

`myInference.published` is the one contract a host's inference adapter
publishes for operator tooling: llama.cpp (`../_llama-cpp/`) and Basalt
(`../_basalt/`) each fill it, and consumers read it instead of either engine's
options. Its fields and types are in the generated
[option reference](../../../docs/reference/options.md); `common.nix` declares
the type and `published.nix` the option.

- **`engine`** names the adapter, for the few operator tasks that really
  differ per engine (`task llm:models*`: GGUF cache versus Basalt packs).
- **`cudaCapabilities`** lets fleet consumers compile GPU tools without
  reading an engine's options. Each adapter normalizes its own setting:
  llama.cpp publishes `myLlamaCpp.cudaCapabilities`, Basalt wraps
  `myBasalt.cudaCapability` in a list, and an adapter without CUDA publishes
  `[]`. `thermal-bench` compiles gpu-burn for the fleet's unique capabilities,
  sorted by version; empty lists contribute no architectures.
- **`evalTargets`** is the evaluation export `task llm:radar`, `task llm:gate`
  and the `llm-radar` flake check read, built by `mkEvaluationExport`. Its
  sizing fields are llama.cpp-shaped; an adapter for another engine translates
  into them inside the adapter (Basalt maps its 8-bit KV formats to `q8_0`),
  never in a consumer. It stays a plain attrset, so its JSON is exactly the
  export; `evalTargetsProblems` checks its shape (every target field, and the
  `engine` discriminator an engine other than llama.cpp adds), and an
  assertion fails the host on any departure.
- **`operator`** is where tasks reach the server on its host: cache directory,
  port, base URL, configured model names, pi thinking maps, and the
  credential as `apiKeyFile` plus `apiKeyFormat` (`env` with `apiKeyEnvVar`,
  or `raw`). Tasks read the key only through `scripts/llm-api-key.sh`, which
  understands both formats, so an adapter publishes the file its server
  already reads instead of rendering a copy for the tasks.

An adapter imports `published.nix` and, when enabled, adds its contract to
the internal `myInference.adapters`; `published` is the single entry. An
assertion allows one enabled adapter per host. Adapters never define
`published` directly: the module system counts every definition of a
read-only option, `mkIf false` ones included.

`myLlamaCpp.operator` / `evalTargets` and `myBasalt.operator` / `evalTargets`
are transitional read-only aliases of the contract; read
`myInference.published` instead.

`scripts/llm-host-attr.sh` is how tasks read it, and `task llm:radar` takes
its hosts from every configuration that publishes it. The
`inference-contract` flake check proves every publishing host carries
exactly the declared keys with their declared types and a well-shaped
export, that both engines are published somewhere, that enabling both
adapters fails the one-adapter assertion, and that malformed exports
(`{ }`, a target missing a sizing field) fail.

## The fleet view

`flake.lib.inferenceFleet.<host>` is the cross-host view: for every
configuration that publishes `myInference.published`, that contract
unchanged plus `lanAddress`, the host's `hostSpecs.<host>.lanAddress` (a
name or IP other LAN hosts reach it at). `fleet.nix` builds it. A consumer
on another host, a Taskfile task or a client table reads it instead of
restating a host's address, port or aliases: the address is `lanAddress`,
the port `operator.port`, the aliases the names of `evalTargets.targets`.
`operator.baseUrl` is the serving host's loopback URL and no use elsewhere.
Modules read it as `inputs.self.lib.inferenceFleet` (or flake-parts'
`config.flake.lib.inferenceFleet`); tasks read
`nix eval --json .#lib.inferenceFleet`.

The fleet reads nothing of a configuration but `myInference.published`, so
any other setting, on any host, may read any entry, the host's own
included. Nothing that feeds `published` may read the fleet: the
dependency runs from producer to fleet only.

The `inference-fleet` flake check forces the whole fleet (an evaluation
cycle through it fails there) and proves its hosts are exactly the
publishing configurations, each entry the producer's contract plus a
non-null `lanAddress`. It then evaluates the flake again from its own
modules with `flake.lib.inferenceFleet` replaced by a throw, which every
route to the fleet sees: a flake-parts module's captured `inputs.self` or
`config.flake.lib`, and the NixOS and Home Manager `inputs` arguments
passed on from them. Every publishing host must publish the same contract
there. The check proves the guard by a producer reading the fleet through
each of those routes, which must fail it, and proves own-entry reads by
probes on every route outside `published`, which must evaluate.

## The workstation gateway

`flake.lib.workstationLlmGateway` is the gateway server the workstations'
agents (`modules/programs/vibes.nix`), the coding sandbox's `llm` session
secret (`modules/programs/coding-sandbox.nix`) and `task llm:agent-eval`
reach every backend through. `modules/flake/lib.nix` names that server once
(`workstationGatewayHost`); `workstation-gateway.nix` builds the view:

- **`host`** is the selected server, for diagnostics and docs.
- **`routes.<backend>`** has one entry per `inferenceFleet` host, each the
  server's `myLlmGateway.routes.<backend>` unchanged (route name, public
  host, `/v1` URL, aliases). Reading a backend the server does not front
  fails naming the server.
- **`credential`** is the server's `myLlmGateway.credential`: references
  (`envVar`, `sopsFile`, `key`), never the value.

An unknown server, one without the gateway module and one fronting nothing
fail evaluation. The gateway server and the backend are separate choices: a
consumer picks a backend by its `inferenceFleet` host name and reaches it
through this one server. Modules read `inputs.self.lib.workstationLlmGateway`;
tasks read `nix eval --json .#lib.workstationLlmGateway`. Server apps choose
their own gateway (their own `config.myLlmGateway`, or a named server's) and
do not read this view.

The view reads the server's `myLlmGateway` and the fleet's host names only,
so the dependency runs from producer to fleet to gateway to this view to
clients; nothing feeding `myInference.published` or `myLlmGateway` may read
it. The `workstation-llm-gateway` flake check forces the view, proves it is
the selected server's publication, exercises other selections with
synthetic configurations and with hpp-1 (which fronts only part of the
fleet), proves luna's and terra's providers follow a replaced view, terra's
own backend included, and guards producers with a rebuild that replaces
the view by a throw.
