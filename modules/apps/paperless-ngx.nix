# Paperless-ngx - document management + OCR
#
# Native services.paperless (units paperless-{scheduler,task-queue,consumer,
# web}, plus a private redis on a unix socket). OIDC against authentik, Home
# group, via django-allauth's openid_connect provider:
# PAPERLESS_SOCIALACCOUNT_PROVIDERS is a single-line JSON blob built from sops
# placeholders. The blob must stay single-quoted: systemd's EnvironmentFile
# parser strips the quotes, but `paperless-manage` sources the same file in
# bash (as the paperless user, hence the template owner below), where an
# unquoted value loses its inner double quotes and Django dies on json.loads.
#
# Secret key: all four units take PAPERLESS_SECRET_KEY from the sops env
# file, so the upstream paperless-secret-key.service only creates the empty
# shim file the units' EnvironmentFile list expects. It needs its own sops
# ordering edge; see the systemd.services block below.
#
# Package and module come from nixpkgs-unstable (per-package overlay, see
# docs/agents/app-packaging.md): the 3.x package needs the 3.x module, so
# disabledModules swaps the stable module out.
#
# The 3.x package hard-wires the AI subsystem's deps (llama-index,
# sentence-transformers, CPU torch) with no opt-out (~5 GB closure). Both
# halves are used: chat/classification against terra's Basalt server, and
# in-process embeddings; see the AI block in `settings`. The embedding vector
# store (`<dataDir>/llm_index`, SQLite + sqlite-vec) and model cache
# (`<dataDir>/hf_cache`) live in the preserved stateDir; backups exclude the
# index but keep the cache — see the `myAppState` backup policy and
# PAPERLESS_LLM_INDEX_TASK_CRON below.
{ inputs, ... }:
{
  flake.modules.nixos.paperless-ngx =
    {
      config,
      hostSpec,
      lib,
      pkgs,
      ...
    }:
    let
      pkgsUnstable = import inputs.nixpkgs-unstable {
        inherit (pkgs.stdenv.hostPlatform) system;
        inherit (pkgs) config;
      };
      # ocrmypdf's suite fails on the pinned nixpkgs (grafted-text-layer and
      # PDF/A validation-timing tests) and takes 30-50 minutes on CI; the
      # tests exercise ocrmypdf, not this deployment. Tracked in #1543.
      paperlessPackage = pkgsUnstable.paperless-ngx.override {
        extraPythonPackageOverrides = _final: prev: {
          ocrmypdf = prev.ocrmypdf.overridePythonAttrs { doCheck = false; };
        };
      };

      paperlessHost = "paperless-ngx.${hostSpec.serverDomain}";
      port = 8010;
      dataDir = "/var/lib/paperless-ngx";
      paperlessUnits = [
        "paperless-scheduler.service"
        "paperless-task-queue.service"
        "paperless-consumer.service"
        "paperless-web.service"
      ];
      pg = config.myPostgresApp.paperless-ngx;

      # Both LLM backends are chosen here by host, never by URL: vision OCR
      # uses amos1's always-on `vision` through amos1's gateway, and
      # classification uses terra's `text` directly (see the AI block in
      # `settings`). Both hosts' servers enforce the key amos1's gateway
      # publishes as its credential (modules/apps/llm-gateway.nix).
      amos1Gateway = inputs.self.nixosConfigurations.amos1.config.myLlmGateway;
      llmCredential = amos1Gateway.credential;
      terraBackend = inputs.self.lib.inferenceFleet.terra;

      # Post-consume hook (#986): when tesseract's text reads poorly
      # (handwriting, phone photos), append a vision-model transcription.
      # Logic and calibration are in _paperless-ngx/vision-ocr.py.
      #
      # Runs inside Django via `paperless-ngx shell -c` rather than PATCHing
      # through the REST API, which would need an API token, a user and a
      # secret for a script that already runs as the paperless user.
      #
      # Uses amos1's always-on `vision` alias from both servers, through the
      # route amos1's gateway publishes for its own backend, so hpp-1 calls
      # the same URL. A /v1/* request with an Authorization header bypasses
      # forward-auth (modules/apps/authentik.nix), so PAPERLESS_AI_LLM_API_KEY
      # must be the gateway's credential, which amos1's llama-server enforces.
      #
      # The package is `config.services.paperless.package`, not
      # `paperlessPackage`: the upstream module's `apply` re-overrides
      # tesseract, so only the former is the derivation the units run.
      visionOcr = pkgs.writeShellApplication {
        name = "paperless-vision-ocr";
        runtimeInputs = [ pkgs.poppler-utils ];
        text = ''
          export VISION_OCR_ENDPOINT=${amos1Gateway.routes.amos1.url}
          export VISION_OCR_MODEL=vision
          export VISION_OCR_WORDLIST=${pkgs.scowl}/share/dict/wcanadian.60
          exec ${config.services.paperless.package}/bin/paperless-ngx shell \
            -c "exec(open('${pkgs.writeText "vision-ocr.py" (builtins.readFile ./_paperless-ngx/vision-ocr.py)}').read())"
        '';
      };
    in
    {
      myObservability.monitoredSystemdUnits = [ "paperless(-.+)?" ];

      myRecovery.apps.paperless-ngx = {
        kind = "postgres";
        order = 180;
        units = paperlessUnits;
        stateRefs = [
          {
            kind = "native";
            name = "paperless-ngx";
          }
        ];
        inherit (pg.connection) database;
        # The deepest unauthenticated check. Every template render, the login
        # page included, runs `documents.context_processors.settings`, which
        # counts users and documents, so a missing schema fails it; so does
        # the data-dir ownership check (see myAppState below) keeping the web
        # unit down. /api/status/ would also cover redis and celery, but it
        # needs a token. `localhost` is in Django's allowed hosts.
        health.url = "http://localhost:${toString port}/accounts/login/";
      };

      # The 3.x package needs the 3.x module (see the header).
      disabledModules = [ "services/misc/paperless.nix" ];
      imports = [ "${inputs.nixpkgs-unstable}/nixos/modules/services/misc/paperless.nix" ];

      myPostgresApp.paperless-ngx.consumerService = paperlessUnits;

      sops = {
        # No restartUnits here: the key is only consumed through
        # templates."paperless-ngx.env" (built by myAuthentik.oidcApps
        # from extraEnvLines below), which already carries them.
        secrets."paperless-ngx/secret_key".sopsFile = hostSpec.sopsFile;

        # The LLM bearer token, declared from the credential reference the
        # gateway publishes; a host whose own gateway declares it too gets
        # one merged secret. No restartUnits: it is read only through
        # templates."paperless-ngx.env", which carries them.
        secrets.${llmCredential.key}.sopsFile = llmCredential.sopsFile;

        # `paperless-manage` runs `runuser --user=paperless` and then
        # sources environmentFile in bash, so the service user must be
        # able to read it (#1226); the units read EnvironmentFile= as root
        # before dropping privileges. Merges with the content/restartUnits
        # myAuthentik.oidcApps sets. Every value in the file already
        # reaches the paperless user through its own units' environment.
        templates."paperless-ngx.env".owner = config.services.paperless.user;
      };

      myAuthentik.oidcApps.paperless-ngx = {
        clientType = "public";
        authentikGroup = "Home";
        grantTypes = [
          "authorization_code"
          "refresh_token"
        ];
        redirectUris = [
          {
            matchingMode = "strict";
            url = "https://paperless-ngx.@serverDomain@/accounts/oidc/authentik/login/callback/";
          }
          {
            matchingMode = "strict";
            url = "x-paperless://oidc-callback";
          }
        ];
        appRestartUnit = paperlessUnits;
        clientCredsInAppEnv = false;
        displayName = "Paperless-ngx";
        extraEnvLines = ''
          PAPERLESS_DBPASS=${config.sops.placeholder.${pg.secretName}}
          PAPERLESS_SECRET_KEY=${config.sops.placeholder."paperless-ngx/secret_key"}
          PAPERLESS_AI_LLM_API_KEY=${config.sops.placeholder.${llmCredential.key}}
          PAPERLESS_SOCIALACCOUNT_PROVIDERS='{"openid_connect":{"OAUTH_PKCE_ENABLED":true,"APPS":[{"provider_id":"authentik","name":"Authentik","client_id":"${
            config.sops.placeholder."paperless-ngx/oidc_client_id"
          }","secret":"${
            config.sops.placeholder."paperless-ngx/oidc_client_secret"
          }","settings":{"server_url":"${config.myAuthentik.oidcApps.paperless-ngx.discoveryUrl}","fetch_userinfo":true}}],"SCOPE":["openid","profile","email"]}}'
        '';
        homepage = {
          group = "Home";
          icon = "paperless-ngx";
          description = "Documents";
        };
      };

      services.paperless = {
        enable = true;
        package = paperlessPackage;
        inherit dataDir port;
        address = "127.0.0.1";
        environmentFile = config.sops.templates."paperless-ngx.env".path;
        settings = {
          # Don't switch to the module's `database.createLocally`: it
          # forces the role/db name `paperless`, a destructive migration
          # from the existing `paperless_ngx`.
          PAPERLESS_DBENGINE = "postgresql";
          PAPERLESS_DBHOST = pg.connection.host;
          PAPERLESS_DBPORT = toString pg.connection.port;
          PAPERLESS_DBNAME = pg.connection.database;
          PAPERLESS_DBUSER = pg.connection.user;

          PAPERLESS_URL = "https://${paperlessHost}";
          PAPERLESS_OCR_LANGUAGE = "eng";
          PAPERLESS_USE_X_FORWARD_HOST = true;
          PAPERLESS_USE_X_FORWARD_PORT = true;
          PAPERLESS_PROXY_SSL_HEADER = [
            "HTTP_X_FORWARDED_PROTO"
            "https"
          ];

          # OIDC via django-allauth.
          PAPERLESS_ENABLE_ALLAUTH = true;
          PAPERLESS_APPS = "allauth.socialaccount.providers.openid_connect";
          PAPERLESS_SOCIAL_AUTO_SIGNUP = true;
          PAPERLESS_SOCIALACCOUNT_ALLOW_SIGNUPS = true;
          PAPERLESS_LOGOUT_REDIRECT_URL = config.myAuthentik.oidcApps.paperless-ngx.logoutUrl;

          # AI-assisted classification (#527): correspondent / type /
          # tags / title suggestions from terra's `text` (Basalt). Text-only:
          # the classifier reads `doc.content`; handwriting reaches that via
          # the post-consume hook (`visionOcr` above).
          #
          # Suggestions are pull-only: the document detail page's
          # suggestions call, or an AI workflow action (a DB object
          # nobody has created). Consumption never touches the LLM, so
          # terra being powered off degrades this to a 503 on that one
          # endpoint rather than breaking intake.
          #
          # Careful: `AIConfig.__post_init__` is `app_config.X or
          # settings.X` for every field below, so a non-empty value saved
          # on the UI's AI configuration page silently wins over what is
          # declared here — the same trap as Home Assistant's `.storage`.
          # Configure this from the module, never from the web UI.
          PAPERLESS_AI_ENABLED = true;

          # OpenAILike: plain /v1/chat/completions with a bearer token.
          # That token is PAPERLESS_AI_LLM_API_KEY, set in extraEnvLines
          # above — `settings` renders into /nix/store, so it can't hold
          # a secret. The classifier asks for a tool call
          # (`chat_with_tools(tool_required=True)`), which Basalt holds
          # to the tool's schema with its built-in grammar.
          PAPERLESS_AI_LLM_BACKEND = "openai-like";

          # terra's server directly over the LAN, not the llm-terra HTTPS
          # route: `PinnedHostHTTPTransport` resolves the endpoint once and
          # pins the address, so this must be a name that resolves to
          # terra's LAN IP from a server (a tailnet name would not): its
          # published `lanAddress`. terra's firewall allows both servers.
          # Both servers use terra rather than amos1's own `text` alias
          # because terra's RTX 5080 runs the better model. Paperless's SSRF guard
          # (PAPERLESS_AI_LLM_ALLOW_INTERNAL_ENDPOINTS) allows private
          # addresses by default.
          PAPERLESS_AI_LLM_ENDPOINT = "http://${terraBackend.lanAddress}:${toString terraBackend.operator.port}/v1";

          # The role alias, not the model name (`myBasalt.models` on terra),
          # so swapping models stays a change to modules/hosts/terra.nix.
          PAPERLESS_AI_LLM_MODEL = "text";

          # Default is 8192; this is the context terra's `text` serves. Safe
          # to match it exactly: llama-index's PromptHelper reserves 512
          # tokens for the reply before it truncates document content to fit.
          PAPERLESS_AI_LLM_CONTEXT_SIZE = terraBackend.evalTargets.targets.text.contextTokens;

          # Embeddings, and with them the RAG index (#557). There is no
          # separate index switch: `AIConfig.llm_index_enabled` is just
          # `ai_enabled and llm_embedding_backend`, so naming a backend
          # here is what creates the vector store, schedules the nightly
          # `llmindex_index` rebuild, keeps the index in step with
          # consume/edit/delete, and lets `ai_classifier.py` take its
          # RAG path (`retrieve_similar_nodes` + taxonomy weighting)
          # instead of `build_prompt_without_rag`. Chat has no non-RAG
          # fallback at all.
          #
          # huggingface rather than pointing the `openai-like` embedding
          # backend at terra: terra serves one model at a time and has no
          # embedding model at all, so one suggestion — retrieve with an
          # embedding model, then classify with `text` — would swap models
          # on every request.
          PAPERLESS_AI_LLM_EMBEDDING_BACKEND = "huggingface";

          # Upstream's default, pinned: the `vec0` store's vectors are fixed
          # at the model's dimension, so an upstream default change would
          # invalidate every stored embedding.
          #
          # Runs on CPU (nixpkgs' default torch); MiniLM at ingest rates
          # doesn't need a GPU, and CUDA would mean overriding paperless's
          # python set and competing with Jellyfin for amos1's GPU.
          #
          # First use downloads ~90 MB into the dataDir's `hf_cache`,
          # so a cold rebuild needs the network before suggestions work.
          PAPERLESS_AI_LLM_EMBEDDING_MODEL = "sentence-transformers/all-MiniLM-L6-v2";

          # Upstream schedules the index task at 02:10 (the "Rebuild LLM
          # index" entry in `paperless/settings/custom.py`), which lands
          # between the 02:00 postgres dump and the 03:00-03:30 restic run.
          # 07:10 is clear of those and of ~03:46 nix-optimise, ~05:18
          # nixos-upgrade and ~06:34 podman-image-prune. Local time, not UTC:
          # the module sets PAPERLESS_TIME_ZONE from the system zone, and
          # celery beat reads these crons in it.
          #
          # Normally incremental (re-embeds only changed documents). The slot
          # matters because, with the index excluded from backups, this task
          # is the only unattended thing that recreates it after a restore.
          #
          # Don't set "disable": the index would then need a human to rebuild
          # it, and the vec0 compaction that reclaims deleted rows would stop.
          PAPERLESS_LLM_INDEX_TASK_CRON = "10 7 * * *";

          # Not a paperless setting: `settings` is a freeform env set and
          # the only surface reaching both the units and `paperless-manage`.
          # That wrapper re-sudos with `-E`, so a root invocation keeps
          # HOME=/root and huggingface_hub dies with EACCES reading
          # `$HOME/.cache/huggingface/token`. HF_HOME in the dataDir avoids
          # that and keeps all huggingface artefacts in one place.
          HF_HOME = "${dataDir}/hf_cache";
        };
      };

      # The embedding model runs through oneDNN, which JITs kernels, so
      # upstream's `MemoryDenyWriteExecute = true` makes every forward pass
      # fail with `could not create a primitive`. Only the worker and web
      # units embed; the scheduler and consumer never load torch and keep
      # MDWE.
      systemd.services = {
        paperless-task-queue.serviceConfig.MemoryDenyWriteExecute = lib.mkForce false;
        paperless-web.serviceConfig.MemoryDenyWriteExecute = lib.mkForce false;

        # The celery worker runs consume_file and so the post-consume
        # script. Not in `services.paperless.settings`: the wrapper reads
        # `services.paperless.package`, whose `apply` reads `settings`, so
        # that would recurse.
        paperless-task-queue.environment.PAPERLESS_POST_CONSUME_SCRIPT = lib.getExe visionOcr;

        # paperless-secret-key.service reads the sops env file but isn't in
        # `paperlessUnits`, so myPostgresApp/myAuthentik don't order it
        # after sops. Its EnvironmentFile has no `-` prefix and all four
        # units `Requires=` it, so losing the boot race to sops takes the
        # whole app down; a failed oneshot with RemainAfterExit never
        # retries (#580).
        paperless-secret-key = {
          after = [ "sops-install-secrets.service" ];
          wants = [ "sops-install-secrets.service" ];
        };
      };

      # Paperless's startup check fails unless the top-level data dir is
      # owned by the paperless user; preservation defaults it to root.
      myAppState.paperless-ngx = {
        stateDir = dataDir;
        user = "paperless";
        group = "paperless";
        # The vector store is a live SQLite file derived entirely from
        # postgres, so it is excluded and re-embedded after a restore.
        #
        # Don't drop this exclude: paperless only checks that the index
        # table exists, so a torn-but-openable snapshot would read as valid
        # forever (suggestions silently lose RAG, chat breaks). An absent
        # index is the only damaged state it detects. `recovery:app` restores
        # the whole data dir with `restic restore --delete`, which removes
        # the index (`restoreDeletesExcluded`); `recovery:test:full` asserts
        # that.
        #
        # `hf_cache` (~90 MB, immutable) stays in the backup so the re-embed
        # doesn't depend on huggingface.co during disaster recovery.
        #
        # Revisit if a full re-embed stops taking minutes (#558).
        backup = {
          exclude = [ "llm_index" ];
          restoreDeletesExcluded = true;
        };
      };

      # Redis holds queued celery/OCR work for paperless, so preserve it
      # across reboots but keep it out of restic: restoring a stale queue
      # must never resurrect old tasks. State lives in the Redis unit's own
      # directory, owned by the redis-paperless user/group at mode 0700.
      myAppState.paperless-redis = {
        stateDir = "/var/lib/redis-paperless";
        user = "redis-paperless";
        group = "redis-paperless";
        mode = "0700";
        backup = false;
      };

      services = {
        # Loopback TCP for redis_exporter only (the redisScrapeTargets entry
        # below); paperless uses the unix socket.
        redis.servers.paperless = {
          port = 6382;
          bind = "127.0.0.1";
        };
      };

      # The services.paperless module enables the server above; scrape it
      # while it does and keeps the loopback port.
      myObservability.redisScrapeTargets.paperless-ngx =
        let
          redis = config.services.redis.servers.paperless;
        in
        lib.mkIf (redis.enable && redis.port != 0) {
          url = "redis://127.0.0.1:${toString redis.port}";
          instanceLabel = "paperless";
        };

      myCaddy.apps.paperless-ngx = {
        host = paperlessHost;
        upstream.port = port;
      };
    };
}
