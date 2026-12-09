# Paperless-ngx - document management + OCR
# Native services.paperless from nixpkgs (4 systemd units:
# paperless-{scheduler,task-queue,consumer,web}; the module also wires
# a private redis instance on a unix socket via
# services.redis.servers.paperless). OIDC against authentik gated to
# the Home group; speaks OIDC via django-allauth with the
# openid_connect provider, so PAPERLESS_SOCIALACCOUNT_PROVIDERS is a
# single-line JSON blob with the client credentials and discovery URL
# (constructed inline so secrets never leave sops). The blueprint
# pins the redirect URI to /accounts/oidc/authentik/login/callback/.
# The blob is single-quoted: systemd's EnvironmentFile parser strips
# the outer quotes, but `paperless-manage` sources the same file in
# bash (as the paperless user, hence the template's owner below),
# where an unquoted value loses its inner double quotes and Django
# dies on json.loads at import time.
#
# Postgres uses the existing `paperless_ngx` role/db over TCP +
# password (myPostgresApp helper). The upstream module's
# `database.createLocally = true` path would force the role/db to
# rename to `paperless`, so we point at the existing role over TCP
# instead.
#
# Secret-key handling: all four units take PAPERLESS_SECRET_KEY from
# the sops env file. The upstream module's paperless-secret-key.service
# only generates a key when the env file doesn't supply one; because
# ours does, it just creates the empty shim file the units'
# EnvironmentFile list expects (ours is listed second, so it wins).
# That shim unit reads the sops env file too, and needs its own
# ordering edge against sops — see the systemd.services block below.
#
# Version currency: nixos-26.05 pins 2.20.15, the tail of the old
# major, while upstream is on 3.x. Per docs/agents/app-packaging.md ("wire a per-package
# overlay rather than flipping the whole flake to unstable") the
# package comes from nixpkgs-unstable. The 2.x -> 3.x module changed
# in lockstep with the package (Whoosh → Tantivy index with its own
# tmpfiles dir and a `reindex --if-needed` migration, the secret-key
# service above, `passthru.dependencies` instead of
# `propagatedBuildInputs` for the web unit's PYTHONPATH), so the
# stable module cannot drive a 3.x package — disabledModules swaps in
# the unstable module to match. Both track the flake's
# nixpkgs-unstable input, which the flake-update workflow bumps.
#
# Upgrade notes (2.20.15 → 3.x, #526): the scheduler preStart runs
# `migrate` then `document_index reindex --if-needed`, which converts
# the Whoosh index to Tantivy in place. One-way — take a restic
# snapshot first.
#
# Closure cost: 3.x hard-wires the AI subsystem's deps (llama-index +
# sentence-transformers + a CPU torch) into the package with no
# nixpkgs opt-out, taking it from 2.8 GB to 5.1 GB even with
# PAPERLESS_AI_ENABLED off. Both halves of that subsystem are now paid
# for: chat and classification run against terra's llama-server
# (#527), and embeddings run in-process on the bundled CPU torch
# (#557) — see the AI block in `settings` below.
#
# The embedding half puts a vector store on disk at
# `<dataDir>/llm_index/llmindex.db` (SQLite + sqlite-vec, WAL) and a
# downloaded model cache at `<dataDir>/hf_cache`. Both land inside the
# preserved stateDir, so impermanence is handled. Backups treat the two
# differently — the index is excluded and re-embedded, the model cache is
# kept — and the nightly index task moves out of the backup window; see
# the restic exclude and PAPERLESS_LLM_INDEX_TASK_CRON below (#558).
{ inputs, hostSpecs, ... }:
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
      # Pin just the paperless package (and, via disabledModules below,
      # its NixOS module) to unstable; the rest of the system stays on
      # stable.
      pkgsUnstable = import inputs.nixpkgs-unstable {
        inherit (pkgs.stdenv.hostPlatform) system;
        inherit (pkgs) config;
      };
      paperlessPackage = pkgsUnstable.paperless-ngx;

      paperlessHost = "paperless-ngx.${hostSpec.serverDomain}";
      authentikHost = "authentik.${hostSpec.serverDomain}";
      port = 8010;
      dataDir = "/var/lib/paperless-ngx";
      paperlessUnits = [
        "paperless-scheduler.service"
        "paperless-task-queue.service"
        "paperless-consumer.service"
        "paperless-web.service"
      ];

      # Post-consume hook (#986): when a document's text came from
      # tesseract and reads poorly (handwriting, phone photos), append a
      # transcription from a vision model. The logic and its calibration
      # are in _paperless-ngx/vision-ocr.py.
      #
      # It runs as `paperless-ngx shell -c`, inside Django, rather than
      # PATCHing content through the REST API: that would need an API
      # token, a user to own it, and a secret to hold it, all for a script
      # that already runs as the paperless user. The script then does what
      # the API's update view does: save, document_updated, reindex.
      #
      # amos1's `vision`, from both servers. It's always on, unlike terra.
      # On the two calibration documents its Qwen3-VL-4B read the
      # handwriting at least as well as terra's 8B. It goes through
      # amos1's HTTPS route rather than loopback so hpp-1 can use the same
      # URL. A /v1/* request carrying an Authorization header takes the
      # route's forward-auth bypass, and Caddy passes the header through
      # untouched (modules/apps/authentik.nix). So the hook's own
      # PAPERLESS_AI_LLM_API_KEY must be the `llama-cpp/api_key` that
      # amos1's llama-server enforces, which it is. There is no cross-host
      # endpoint contract (`myServiceEndpoints` is host-local), so the URL
      # is built from amos1's hostSpec plus llm.nix's `llm.` route name.
      # Consumption is rare and not latency-bound, so a cold model load on
      # the first page is fine.
      #
      # The package is `config.services.paperless.package`, not
      # `paperlessPackage`: the upstream module's `apply` re-overrides
      # tesseract, so only the former is the derivation the units run.
      visionOcr = pkgs.writeShellApplication {
        name = "paperless-vision-ocr";
        runtimeInputs = [ pkgs.poppler-utils ];
        text = ''
          export VISION_OCR_ENDPOINT=https://llm.${hostSpecs.amos1.serverDomain}/v1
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
        paths = [ "/var/lib/paperless-ngx" ];
        database = "paperless_ngx";
        # The deepest unauthenticated check. Every template render, the login
        # page included, runs `documents.context_processors.settings`, which
        # counts users and documents, so a missing schema fails it; so does
        # the data-dir ownership check (see myAppState below) keeping the web
        # unit down. /api/status/ would also cover redis and celery, but it
        # needs a token.
        # Paperless accepts localhost in Django’s allowed hosts.
        health.url = "http://localhost:${toString port}/accounts/login/";
      };

      # The 3.x package needs the 3.x module (see the header comment).
      disabledModules = [ "services/misc/paperless.nix" ];
      imports = [ "${inputs.nixpkgs-unstable}/nixos/modules/services/misc/paperless.nix" ];

      myPostgresApp.paperless-ngx.consumerService = paperlessUnits;

      sops = {
        # No restartUnits here: the key is only consumed through
        # templates."paperless-ngx.env" (built by myAuthentik.oidcApps
        # from extraEnvLines below), which already carries them.
        secrets."paperless-ngx/secret_key".sopsFile = hostSpec.sopsFile;

        # llama-server's bearer token, for PAPERLESS_AI_LLM_API_KEY below.
        # llm.yaml rather than the host file because it is the fleet-wide
        # key `myLlamaCpp` enforces wherever it runs (see
        # modules/system/llama-cpp.nix). Both servers already declare this
        # same secret through modules/apps/llm-caddy-auth.nix; the
        # definitions are identical, so the module system merges them.
        secrets."llama-cpp/api_key".sopsFile = "${inputs.nix-secrets}/sops/llm.yaml";

        # `paperless-manage` runs `runuser --user=paperless` and then
        # sources environmentFile in bash, so the service user must be
        # able to read it (#1226); the units read EnvironmentFile= as root
        # before dropping privileges. Merges with the content/restartUnits
        # myAuthentik.oidcApps sets. Every value in the file already
        # reaches the paperless user through its own units' environment.
        templates."paperless-ngx.env".owner = config.services.paperless.user;
      };

      myAuthentik.oidcApps.paperless-ngx = {
        blueprintsDir = ./paperless-ngx-blueprints;
        appRestartUnit = paperlessUnits;
        clientCredsInAppEnv = false;
        displayName = "Paperless-ngx";
        extraEnvLines = ''
          PAPERLESS_DBPASS=${config.sops.placeholder."paperless-ngx/db_password"}
          PAPERLESS_SECRET_KEY=${config.sops.placeholder."paperless-ngx/secret_key"}
          PAPERLESS_AI_LLM_API_KEY=${config.sops.placeholder."llama-cpp/api_key"}
          PAPERLESS_SOCIALACCOUNT_PROVIDERS='{"openid_connect":{"OAUTH_PKCE_ENABLED":true,"APPS":[{"provider_id":"authentik","name":"Authentik","client_id":"${
            config.sops.placeholder."paperless-ngx/oidc_client_id"
          }","secret":"${
            config.sops.placeholder."paperless-ngx/oidc_client_secret"
          }","settings":{"server_url":"https://${authentikHost}/application/o/paperless-ngx/.well-known/openid-configuration","fetch_userinfo":true}}],"SCOPE":["openid","profile","email"]}}'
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
          # Reuse the existing paperless_ngx role/db — the module's
          # `database.createLocally` path would rename them to
          # `paperless`, which would mean a destructive SQL migration.
          PAPERLESS_DBENGINE = "postgresql";
          PAPERLESS_DBHOST = "127.0.0.1";
          PAPERLESS_DBPORT = "5432";
          PAPERLESS_DBNAME = "paperless_ngx";
          PAPERLESS_DBUSER = "paperless_ngx";

          PAPERLESS_URL = "https://${paperlessHost}";
          PAPERLESS_OCR_LANGUAGE = "eng";
          PAPERLESS_USE_X_FORWARD_HOST = true;
          PAPERLESS_USE_X_FORWARD_PORT = true;
          PAPERLESS_PROXY_SSL_HEADER = [
            "HTTP_X_FORWARDED_PROTO"
            "https"
          ];

          # OIDC via django-allauth — same wiring as the container.
          PAPERLESS_ENABLE_ALLAUTH = true;
          PAPERLESS_APPS = "allauth.socialaccount.providers.openid_connect";
          PAPERLESS_SOCIAL_AUTO_SIGNUP = true;
          PAPERLESS_SOCIALACCOUNT_ALLOW_SIGNUPS = true;
          PAPERLESS_LOGOUT_REDIRECT_URL = "https://${authentikHost}/application/o/paperless-ngx/end-session/";

          # AI-assisted classification (#527): correspondent / type /
          # tags / title suggestions from terra's llama-server. The
          # subsystem is text-only — the classifier reads `doc.content`,
          # which paperless has already produced with tesseract/ocrmypdf
          # — so nothing here wants terra's `vision` alias. Handwriting
          # that tesseract can't read reaches `doc.content` through the
          # post-consume hook instead (`visionOcr` above, #986).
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
          # (`chat_with_tools(tool_required=True)`), which llama-server
          # serves because `--jinja` defaults on — see the tool-calling
          # note in modules/programs/vibes.nix.
          PAPERLESS_AI_LLM_BACKEND = "openai-like";

          # terra's llama-server directly over the LAN, not the
          # llm-terra HTTPS route: every call goes through
          # `PinnedHostHTTPTransport`, which resolves the endpoint once
          # and pins the address, so this has to be the name that
          # resolves to terra's LAN IP from a server (a tailnet name
          # would not). terra's firewall already allows both servers.
          # amos1 serves a `text` alias of its own on :8091, but terra's
          # 5080 carries the better model, so both servers point here.
          # Paperless's SSRF guard
          # (PAPERLESS_AI_LLM_ALLOW_INTERNAL_ENDPOINTS) already defaults
          # to allowing private addresses, so a private endpoint needs no
          # opt-in.
          PAPERLESS_AI_LLM_ENDPOINT = "http://terra.ipreston.net:8080/v1";

          # The router alias, verbatim — not the GGUF name. That is the
          # whole point of the aliases in modules/system/llama-cpp.nix:
          # swapping the model underneath stays a change to
          # modules/hosts/terra.nix.
          PAPERLESS_AI_LLM_MODEL = "text";

          # Default is 8192; terra's `text` serves 131072. Safe to match
          # the served context exactly: llama-index's PromptHelper
          # reserves 512 tokens for the reply before it truncates
          # document content to fit.
          PAPERLESS_AI_LLM_CONTEXT_SIZE = 131072;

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
          # backend at terra: llama-server runs with `--models-max 1`, so
          # one suggestion — retrieve with an embedding model, then
          # classify with `text` — would evict and reload a model on
          # every request. Serving embeddings from terra is llama-cpp
          # module work (an `--embeddings` child, a re-budgeted
          # `--models-max`), not paperless work.
          PAPERLESS_AI_LLM_EMBEDDING_BACKEND = "huggingface";

          # Upstream's own default, pinned explicitly. The store is a
          # `vec0` virtual table whose vectors are fixed at the model's
          # dimension, so a changed default on some future package bump
          # would invalidate every embedding already written; naming the
          # model makes that a diff rather than a surprise.
          #
          # It runs on the CPU: the torch in the paperless closure is
          # nixpkgs' default `cudaSupport = false` build, and MiniLM at
          # document-ingest rates does not need a GPU — making it one
          # would mean overriding paperless's whole python set to
          # torchWithCuda and then competing with Jellyfin transcodes for
          # amos1's 3070. Measure before revisiting.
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
          # The name oversells the task — `llmindex_index` defaults
          # `rebuild=False` and re-embeds only documents whose `modified`
          # differs from the store's, so a quiet night costs a postgres scan
          # and nothing else. What makes the slot matter is the restic exclude
          # below: with the index dropped from snapshots, this task is the
          # only *unattended* thing that recreates it (chat has no trigger of
          # its own, and the suggestions path fires only when someone opens a
          # document). So the run that counts is the full re-embed on the
          # first night after a restore — exactly the one that must not land
          # on top of the backups.
          #
          # Not "disable" (which upstream accepts): that would leave the index
          # unrecoverable without a human, and would also stop the
          # bloat-gated vec0 compaction that reclaims deleted rows.
          PAPERLESS_LLM_INDEX_TASK_CRON = "10 7 * * *";

          # Not a paperless setting: `services.paperless.settings` is a
          # freeform env-var set (the module puts NLTK_DATA and
          # GRANIAN_* through the same attrset), and it is the only
          # surface that reaches both the systemd units and the
          # `paperless-manage` wrapper. huggingface_hub reads
          # `$HF_HOME/token` before every hub request; unset, that is
          # `$HOME/.cache/huggingface/token`, and `paperless-manage`
          # re-sudos with `-E`, so a root invocation of
          # `paperless-manage document_llmindex rebuild` keeps
          # HOME=/root and dies with EACCES on /root/.cache before it
          # indexes anything. Pointing HF_HOME at the dataDir fixes the
          # operator path and keeps every huggingface artefact in the
          # one re-downloadable directory.
          HF_HOME = "${dataDir}/hf_cache";
        };
      };

      # The embedding model runs through oneDNN, which JITs its kernels
      # at first use, so the upstream module's
      # `MemoryDenyWriteExecute = true` turns every forward pass into
      # `RuntimeError: could not create a primitive`. Only these two
      # units embed: the worker owns `update_document_in_llm_index` and
      # the nightly `llmindex_index`, and the web process embeds the
      # query for suggestions and chat. The scheduler (beat, plus a
      # Tantivy reindex in preStart) and the consumer (which hands the
      # embedding off to the worker) never load torch, so they keep the
      # protection. Nothing but MDWE is relaxed.
      systemd.services = {
        paperless-task-queue.serviceConfig.MemoryDenyWriteExecute = lib.mkForce false;
        paperless-web.serviceConfig.MemoryDenyWriteExecute = lib.mkForce false;

        # The celery worker is where consume_file, and so the post-consume
        # script, runs. Set here rather than in `services.paperless.settings`:
        # the wrapper reads `services.paperless.package`, whose `apply`
        # reads `settings` (tesseract languages), so putting it there
        # recurses.
        paperless-task-queue.environment.PAPERLESS_POST_CONSUME_SCRIPT = lib.getExe visionOcr;

        # paperless-secret-key.service reads the same sops-rendered env
        # file as the four units above, but it is neither a postgres
        # consumer nor an OIDC consumer, so it is deliberately absent
        # from `paperlessUnits` and gets no ordering from
        # myPostgresApp/myAuthentik. Those two aggregators are what
        # thread `After=sops-install-secrets.service` onto the four —
        # the postgres helper (paperless-ngx-db-password.service) is
        # After=sops and Before=+WantedBy= its consumerService list —
        # so without this the shim unit races sops at boot. It has no
        # `-` prefix on its EnvironmentFile, and all four units carry
        # `Requires=` on it, so losing that race takes the whole app
        # down until someone restarts it by hand — a `Type=oneshot` +
        # `RemainAfterExit=true` failure retries nothing (#580).
        # Declared here rather than by widening `paperlessUnits`, so the
        # edge is stated where it applies instead of arriving as a side
        # effect of the DB wiring.
        paperless-secret-key = {
          after = [ "sops-install-secrets.service" ];
          wants = [ "sops-install-secrets.service" ];
        };
      };

      # Preservation defaults the bind-mount root to root:root mode
      # 0755, but paperless runs its data-dir writability check at
      # startup (django framework check) and fails if the top-level
      # dir isn't owned by the paperless user — subdirs being owned
      # correctly isn't enough. Match the service user/group.
      myAppState.paperless-ngx = {
        stateDir = dataDir;
        user = "paperless";
        group = "paperless";
      };

      # Not preserved; see myAppStateAudit in modules/system/app-state.nix.
      # profiles/server.nix calls the celery broker ephemeral, but nobody
      # has decided that losing queued tasks on reboot is fine.
      myAppStateAudit.exemptions.paperless-redis = {
        unit = "redis-paperless.service";
        directories = [ "/var/lib/redis-paperless" ];
        disposition = "pending";
        reason = "Unreviewed since the #1024 StateDirectory audit found it; preserve it with `myAppState` or re-declare it `disposable` with the reason.";
      };

      services = {
        # The vector store is a live, unquiesced SQLite file that restic would
        # otherwise snapshot mid-write. Nothing in it is authored — every vector
        # is derived from postgres — so dropping it and letting paperless
        # re-embed is cheaper than teaching mySqliteQuiesce to coexist with
        # myPostgresApp for one app's derived cache.
        #
        # Excluding is load-bearing, not just a saving. `llm_index_exists()` is
        # only "does `document_chunks` appear in sqlite_master", and there is no
        # integrity check or corruption handler anywhere in `paperless_ai/`, so a
        # torn-but-openable file would report "index exists" forever: the nightly
        # would keep taking its incremental branch, suggestions would silently
        # drop to non-RAG (the classifier swallows the retrieval exception) and
        # chat would break with no fallback. An absent index is the only damaged
        # state paperless can actually detect.
        #
        # Restoring clears it rather than leaving it stale: `recovery:app
        # APP=paperless-ngx` goes through `_restore-pg`, whose `restic restore
        # --delete` removes target files that the snapshot does not contain.
        # `recovery:test:full` asserts this with a sentinel in llm_index/.
        #
        # `hf_cache` deliberately stays *in* the backup despite being equally
        # re-downloadable — `--delete` would wipe it too, and the re-embed this
        # exclude depends on cannot start until all-MiniLM-L6-v2 comes back from
        # huggingface.co. ~90 MB of immutable files that dedupe across every
        # snapshot is a cheap way to keep a third-party host off the
        # disaster-recovery path.
        #
        # Priced against a near-empty archive (single-digit documents on both
        # servers as of #558). Revisit if a full re-embed stops being minutes.
        restic.backups.server.exclude = [ "${dataDir}/llm_index" ];

        # Open a loopback TCP port on the upstream module's per-app redis
        # so redis_exporter (in modules/system/victoriametrics.nix) can
        # scrape it. Paperless itself keeps talking to the unix socket;
        # this is metrics-only.
        redis.servers.paperless = {
          port = 6382;
          bind = "127.0.0.1";
        };
      };

      myCaddy.apps.paperless-ngx = {
        host = paperlessHost;
        routeConfig = ''
          reverse_proxy localhost:${toString port}
        '';
      };
    };
}
