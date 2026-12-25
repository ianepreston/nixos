# Wealthfolio - personal investment and net-worth tracker.
#
# Uses the native `services.wealthfolio` module. The
# service uses DynamicUser; its StateDirectory's real storage is therefore
# /var/lib/private/wealthfolio, not the public symlink under /var/lib.
#
# Wealthfolio's own password login stays off because Caddy's Authentik
# forward-auth is the sole login boundary and the listener is loopback-only.
# `secret_key` still protects encrypted broker credentials/API keys at rest and
# signs the app's JWTs, so losing it makes those encrypted values unrecoverable.
#
# ## AI assistant
#
# The assistant talks to the fleet's llama-server router, configured in the UI
# rather than here: the catalog has no OpenAI-compatible provider, so it is
# the `openai` provider with one of this host's `myLlmGateway.routes` URLs
# as its custom base URL and the key `myLlmGateway.credential` names
# (modules/apps/llm-gateway.nix). The app stores the key in its secret store,
# encrypted under `secret_key` above. The catalog only knows OpenAI's own
# models, so a router model has no capabilities until it is ticked as
# tool-capable in the provider settings; without that it chats with no tools.
# All of it is UI state in the profile database, covered by the state and
# backup declarations below. `task llm:wealthfolio-eval` runs upstream's
# live-model suite against a host's router with the same settings.
_: {
  flake.modules.nixos.wealthfolio =
    {
      config,
      hostSpec,
      ...
    }:
    let
      port = 8093;
      stateDir = "/var/lib/private/wealthfolio";
      wealthfolioHost = "wealthfolio.${hostSpec.serverDomain}";
    in
    {
      myObservability.monitoredSystemdUnits = [ "wealthfolio" ];

      myAuthentik.forwardAuthApps.wealthfolio = {
        upstream = {
          inherit port;
          # /mcp is Streamable HTTP with SSE; Caddy must not buffer replies.
          flushInterval = "-1";
        };
        displayName = "Wealthfolio";
        authentikGroup = "Home";
        # /mcp enforces its own Personal Access Token bearer auth and fails
        # closed without one, so external MCP clients bypass forward-auth
        # instead of getting redirected to the Authentik login flow.
        bypassAuthPaths = [ "/mcp*" ];
        homepage = {
          group = "Home";
          icon = "wealthfolio";
          description = "Investment tracker";
        };
      };

      # Wealthfolio's native Agent Access / MCP endpoint mounts /mcp only
      # with WF_MCP_ENABLED=true. Tokens are Personal Access Tokens minted in
      # the app with read-only scopes; the server enforces them per tool. The
      # allowed Host pins the endpoint to this app's vhost behind Caddy.
      systemd.services.wealthfolio.environment = {
        WF_MCP_ENABLED = "true";
        WF_MCP_ALLOWED_HOSTS = wealthfolioHost;
      };

      sops.secrets."wealthfolio/secret_key" = {
        inherit (hostSpec) sopsFile;
        restartUnits = [ "wealthfolio.service" ];
      };

      services.wealthfolio = {
        enable = true;
        inherit port;
        secretKeyFile = config.sops.secrets."wealthfolio/secret_key".path;
        authRequired = false;
        corsAllowOrigins = "https://${wealthfolioHost}";
      };

      # dynamicUser makes the preservation entry match systemd's on-disk
      # owner (nobody:nogroup 0755) rather than resetting it to root 0700
      # under the running service on every tmpfiles re-setup.
      myAppState.wealthfolio = {
        inherit stateDir;
        dynamicUser = true;
      };

      # Wealthfolio keeps one database per profile under a UUID it generates on first
      # start; WF_DB_PATH only names a legacy file to adopt, which never existed
      # here. Glob it so the quiesce follows whichever profile the host has.
      mySqliteQuiesce.apps.wealthfolio.databases = [ "${stateDir}/profiles/*/app.db" ];

      myRecovery.apps.wealthfolio = {
        kind = "sqlite";
        order = 285;
        units = [ "wealthfolio.service" ];
        stateRefs = [
          {
            kind = "native";
            name = "wealthfolio";
          }
        ];
        # DynamicUser's id-mapped StateDirectory persists files as nobody.
        sqliteOwner = "nobody";
        health.url = "http://127.0.0.1:${toString port}/api/v1/healthz";
      };
    };
}
