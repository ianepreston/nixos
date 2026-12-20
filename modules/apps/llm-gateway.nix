# llm-gateway - HTTPS + SSO front doors for the fleet's inference backends
#
# A server lists the inference hosts it fronts in `myLlmGateway.backends`;
# each must publish `myInference.published` (so it appears in
# `flake.lib.inferenceFleet`). For each backend this module generates one
# `myAuthentik.forwardAuthApps` route (with its authentik application and
# homepage tile) and the bearer handling below, and publishes the result as
# `myLlmGateway.routes` plus the consumer credential
# `myLlmGateway.credential`. For each backend in `myLlmGateway.pollMetrics`
# it also generates a `myLlmMetrics.endpoints` entry. Route only: the daemons
# come from the engine adapters (modules/system/_llama-cpp,
# modules/system/_basalt), which also own their state. Nothing here is in
# restic, hence no `recovery:` dispatcher.
#
# The backend on this host is `llm.<serverDomain>` (upstream localhost,
# metrics endpoint `local`); another host's is `llm-<host>.<serverDomain>`
# (upstream its `lanAddress`, metrics endpoint `<host>`). The metrics
# endpoint name is the `llama_server` label the LLM dashboard and alerts
# key on.
#
# One route per backend, never a router merging them: hosts serve the same
# alias names with different models and context (terra's `text` holds
# 131072 tokens, amos1's 32768), so a merged `text` would silently change
# what a client gets.
#
# ## One metrics poller per backend
#
# Fronting a backend and polling its metrics are separate decisions, and
# exactly one configuration in the fleet polls each backend. The collector's
# back-off (modules/apps/llm-metrics.nix) treats any read of an awake
# llama.cpp child as traffic, and two collectors share no state, so each
# one's reads would keep the child awake for the other. Hence
# `pollMetrics` defaults to this host's own backend only: no other host can
# front that one as `local`, and adding a front door to another host's
# backend adds no poller unless the host is listed explicitly. An assertion
# checks the whole of `nixosConfigurations` for a backend listed twice.
#
# ## Fronting another host
#
# A workstation backend (terra) has no caddy, authentik or tailscale of its
# own, so the server proxies to it over the LAN instead of replicating that
# stack. The route 502s while the workstation is powered off; that is
# expected, not a fault. Its `lanAddress` is a name the router registers
# from the DHCP lease, so the host needs a DHCP reservation for the route to
# stay pointed at the right machine.
#
# That hop is plaintext HTTP over the LAN. Only prompt/completion traffic
# and the fleet key cross it, between two machines on the same trusted wired
# segment; a self-signed cert on the backend plus `reverse_proxy https://`
# with a trust override buys little against a threat model where an
# attacker already has the LAN.
#
# ## Why /v1/* bypasses forward-auth, and why the bypass is conditional
#
# OpenAI-compatible clients send a bearer token; they cannot follow an
# authentik login redirect. So the API paths skip forward_auth and are
# gated by a token instead.
#
# Path alone isn't the right condition, though. llama-server enforces its
# key on nearly everything it serves (`/props` and `/slots` as well as
# `/v1/chat/completions`), and only `/`, `/index.html` and the bundles are
# public. So the web UI loads, then its own XHRs 401, and it prompts the
# human for a shared API key they have just earned by logging into
# authentik. Gating on SSO and then demanding the shared secret anyway
# defeats the point of the SSO.
#
# Hence `upstreamBearerEnvVar`: the bypass additionally requires an
# `Authorization` header, so it catches API clients and not browsers, and
# the authentik-gated branch injects the key upstream itself. A browser
# logs into authentik and simply works; an API client presents its own
# token.
#
# The header condition is also the gate for the endpoints upstream leaves
# unkeyed: an unauthenticated request to `/v1/*` lands on authentik instead
# of reaching the server at all. llama.cpp keeps `/v1/health` public, and
# under router mode `/v1/models` enumerates every model *and* its full
# child argv and rendered preset (store path, context size, cache types):
# a fingerprinting leak, not a credential one. Keep the condition
# regardless of which upstream version keys what. Basalt keys `/v1/models`
# the same way, and its `/` is a stats page rather than a chat UI.
#
# ## Keys
#
# One primary key covers every backend: both engines read
# `llama-cpp/api_key` from llm.yaml, so caddy injects the same value on every
# route. A client holding it can reach every backend; the endpoints are not
# isolated from each other. The coding sandbox has its own key
# (`llama-cpp/sandbox_api_key`, #998), revocable without touching the
# fleet's clients.
#
# Whether a backend accepts the sandbox key itself is the engine's
# `myInference.published.acceptsMultipleKeys`. llama-server does (it takes a
# key list), so its route only checks that an `Authorization` header is
# present and leaves the token to the server. Basalt takes exactly one key,
# so its route checks both tokens itself (`bypassBearerEnvVars`), swaps
# either for the primary key on the way upstream and answers any other token
# with a 401; the backend only ever sees the primary key.
#
# Both keys reach caddy as one more EnvironmentFile rather than through
# caddy.nix's own template: they belong to this module, and
# `EnvironmentFile` is a list, so caddy.nix needs no option surface for it.
# restartUnits sits on the template only (docs/agents/app-state.md);
# sops-nix re-renders it whenever either secret rotates.
{ inputs, ... }:
let
  credential = {
    envVar = "LLAMA_API_KEY";
    sopsFile = "${inputs.nix-secrets}/sops/llm.yaml";
    key = "llama-cpp/api_key";
  };
  sandboxEnvVar = "LLAMA_SANDBOX_API_KEY";
  sandboxKey = "llama-cpp/sandbox_api_key";
in
{
  flake.modules.nixos.llm-gateway =
    {
      config,
      lib,
      hostSpec,
      ...
    }:
    let
      cfg = config.myLlmGateway;
      fleet = inputs.self.lib.inferenceFleet;
      isLocal = host: host == hostSpec.hostName;

      # Every other configuration polling one of this host's polled
      # backends. Reading another configuration's `pollMetrics` is no
      # cycle: it depends only on that host's `backends` and hostSpec.
      pollConflicts = lib.concatLists (
        lib.mapAttrsToList (
          other: configuration:
          map (backend: "${backend} is also polled by ${other}") (
            lib.intersectLists cfg.pollMetrics (configuration.config.myLlmGateway.pollMetrics or [ ])
          )
        ) (removeAttrs inputs.self.nixosConfigurations [ hostSpec.hostName ])
      );

      backendProblems = lib.concatMap (
        host:
        if !(fleet ? ${host}) then
          [ "${host} publishes no myInference.published, so it is not in flake.lib.inferenceFleet" ]
        else
          lib.optional (
            !isLocal host && fleet.${host}.lanAddress == null
          ) "${host} has no hostSpecs.${host}.lanAddress, so this host cannot reach it"
      ) cfg.backends;

      # Everything generated for one backend.
      frontDoor =
        host:
        let
          entry = fleet.${host};
          local = isLocal host;
          name = if local then "llm" else "llm-${host}";
        in
        {
          inherit name;
          metricsName = if local then "local" else host;
          address = if local then null else entry.lanAddress;
          inherit (entry) engine acceptsMultipleKeys;
          inherit (entry.operator) port;
          displayName = if local then "LLM" else "LLM (${host})";
          description = if local then "Always-on local inference" else "Local inference on ${host}";
          aliases = lib.mapAttrs (_: target: {
            inherit (target) contextTokens modalities;
          }) entry.evalTargets.targets;
        };
      frontDoors = lib.genAttrs cfg.backends frontDoor;
    in
    {
      imports = [ inputs.self.modules.nixos.llm-metrics ];

      options.myLlmGateway = {
        backends = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [
            "server"
            "workstation"
          ];
          description = ''
            Inference hosts this server fronts, by `flake.lib.inferenceFleet`
            name. Each gets one route: `llm` when it is this host, otherwise
            `llm-<host>` proxied to its `lanAddress`.
          '';
        };

        pollMetrics = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = lib.filter isLocal cfg.backends;
          defaultText = lib.literalMD "this host's own backend, when `backends` lists it";
          example = [
            "server"
            "workstation"
          ];
          description = ''
            The `backends` hosts whose metrics this server polls, each
            becoming one `myLlmMetrics.endpoints` entry. Exactly one
            configuration in the fleet may poll a backend: the collector's
            back-off assumes it is the only reader. A front door to
            another host's backend therefore polls nothing unless that
            host is listed here.
          '';
        };

        routes = lib.mkOption {
          readOnly = true;
          default = lib.mapAttrs (
            _: door:
            let
              inherit (config.myAuthentik.forwardAuthApps.${door.name}) host;
            in
            {
              inherit (door) name aliases;
              inherit host;
              url = "https://${host}/v1";
            }
          ) frontDoors;
          defaultText = lib.literalMD "one entry per `backends` host";
          description = ''
            The front door generated for each backend, keyed by backend
            host: its forward-auth app `name`, its public `host` name, the
            OpenAI API base `url`, and the backend's evaluated `aliases`
            with their `contextTokens` and `modalities`. Each backend's
            aliases are its own; two hosts may serve one alias name with
            different models.
          '';
          type = lib.types.attrsOf (
            lib.types.submodule {
              options = {
                name = lib.mkOption {
                  type = lib.types.str;
                  description = "The `myAuthentik.forwardAuthApps` entry and host label of the route.";
                };
                host = lib.mkOption {
                  type = lib.types.str;
                  description = "Public host name of the route, `<name>.<serverDomain>`, for a client that allowlists by domain.";
                };
                url = lib.mkOption {
                  type = lib.types.str;
                  description = "OpenAI API base URL, `https://<host>/v1`.";
                };
                aliases = lib.mkOption {
                  type = lib.types.attrsOf (
                    lib.types.submodule {
                      options = {
                        contextTokens = lib.mkOption {
                          type = lib.types.ints.positive;
                          description = "Context the backend serves for this alias.";
                        };
                        modalities = lib.mkOption {
                          type = lib.types.listOf lib.types.str;
                          description = "Input modalities the alias accepts.";
                        };
                      };
                    }
                  );
                  description = "The backend's aliases, from its published `evalTargets.targets`.";
                };
              };
            }
          );
        };

        credential = lib.mkOption {
          readOnly = true;
          default = credential;
          defaultText = lib.literalExpression ''
            {
              envVar = "LLAMA_API_KEY";
              sopsFile = "''${inputs.nix-secrets}/sops/llm.yaml";
              key = "llama-cpp/api_key";
            }
          '';
          description = ''
            The client credential every route accepts, by reference: the
            environment variable name clients conventionally read it from
            and the sops file and key holding it. Never the value. A
            consumer declares `sops.secrets.<key>` with this `sopsFile`.
          '';
          type = lib.types.submodule {
            options = {
              envVar = lib.mkOption {
                type = lib.types.str;
                description = "Environment variable name for the key.";
              };
              sopsFile = lib.mkOption {
                type = lib.types.str;
                description = "Encrypted sops file holding the key.";
              };
              key = lib.mkOption {
                type = lib.types.str;
                description = "Key within `sopsFile`.";
              };
            };
          };
        };
      };

      config = lib.mkIf (cfg.backends != [ ]) {
        assertions = [
          {
            assertion = backendProblems == [ ];
            message = "myLlmGateway.backends: ${lib.concatStringsSep "; " backendProblems}.";
          }
          {
            assertion = lib.allUnique cfg.backends;
            message = "myLlmGateway.backends lists a host twice: ${lib.concatStringsSep ", " cfg.backends}.";
          }
          {
            assertion = lib.subtractLists cfg.backends cfg.pollMetrics == [ ];
            message = "myLlmGateway.pollMetrics lists ${lib.concatStringsSep ", " (lib.subtractLists cfg.backends cfg.pollMetrics)}, which myLlmGateway.backends does not front.";
          }
          {
            assertion = pollConflicts == [ ];
            message = "myLlmGateway.pollMetrics: ${lib.concatStringsSep "; " pollConflicts}. Exactly one configuration may poll a backend.";
          }
        ];

        myLlmMetrics.endpoints = lib.mapAttrs' (
          _: door:
          lib.nameValuePair door.metricsName {
            # Loopback for this host's own daemon, matching its listener.
            host = if door.address == null then "127.0.0.1" else door.address;
            inherit (door) port engine;
          }
        ) (lib.getAttrs (lib.intersectLists cfg.pollMetrics cfg.backends) frontDoors);

        myAuthentik.forwardAuthApps = lib.mapAttrs' (
          _: door:
          lib.nameValuePair door.name (
            {
              inherit (door) displayName;
              upstream = {
                inherit (door) port;
              }
              // lib.optionalAttrs (door.address != null) { host = door.address; };
              # dashboard-icons has no llama.cpp or Basalt entry; ollama is
              # the closest local-inference icon in the set.
              iconUrl = "https://raw.githubusercontent.com/homarr-labs/dashboard-icons/main/png/ollama.png";
              bypassAuthPaths = [ "/v1/*" ];
              upstreamBearerEnvVar = credential.envVar;
              homepage = {
                group = "Infrastructure";
                icon = "ollama";
                inherit (door) description;
              };
            }
            // lib.optionalAttrs (!door.acceptsMultipleKeys) {
              bypassBearerEnvVars = [
                credential.envVar
                sandboxEnvVar
              ];
            }
          )
        ) frontDoors;

        sops = {
          secrets.${credential.key}.sopsFile = credential.sopsFile;
          secrets.${sandboxKey}.sopsFile = credential.sopsFile;

          templates."llm-caddy.env" = {
            content = ''
              ${credential.envVar}=${config.sops.placeholder.${credential.key}}
              ${sandboxEnvVar}=${config.sops.placeholder.${sandboxKey}}
            '';
            owner = "caddy";
            restartUnits = [ "caddy.service" ];
          };
        };

        # After caddy.nix's own file: systemd lets a later EnvironmentFile
        # override an earlier one, and caddy's own variables stay its own.
        systemd.services.caddy.serviceConfig.EnvironmentFile = lib.mkAfter [
          config.sops.templates."llm-caddy.env".path
        ];
      };
    };
}
