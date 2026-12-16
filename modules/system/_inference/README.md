# The inference contract

`myInference.published` is the one contract a host's inference adapter
publishes for operator tooling: llama.cpp (`../_llama-cpp/`) and Basalt
(`../_basalt/`) each fill it, and consumers read it instead of either engine's
options. Its fields and types are in the generated
[option reference](../../../docs/reference/options.md); `common.nix` declares
the type and `published.nix` the option.

- **`engine`** names the adapter, for the few operator tasks that really
  differ per engine (`task llm:models*`: GGUF cache versus Basalt packs).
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
exactly the declared keys and a well-shaped export, that both engines are
published somewhere, that enabling both adapters fails the one-adapter
assertion, and that malformed exports (`{ }`, a target missing a sizing
field) fail.
