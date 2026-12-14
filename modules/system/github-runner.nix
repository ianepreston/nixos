# GitHub Actions self-hosted runner.
#
# Imported directly by hosts (not via the `server` profile) so a future
# move to a dedicated runner box is a single import line. Runner
# identity is derived from `hostSpec.hostName`, so dropping this module
# onto another host names the systemd unit / label after that host with
# no further edits.
#
# `myGithubRunner.instances` runs N identical runners side by side so CI
# jobs stop serializing behind one registration (#1307). Instance 1 keeps
# the original identity (unit `github-runner-<host>`, runner name
# `<host>`, user `github-runner`, state dir
# `/var/lib/github-runner/<host>`), so the default of 1 renders exactly
# the pre-#1307 single runner and raising N never re-registers it.
# Instance i >= 2 suffixes `-<i>` onto each of those. Every instance
# carries the same labels, so `runs-on: [self-hosted, nixos]` fans out
# with no workflow change.
#
# Architecture: bare-metal systemd unit (not container, not VM) — the
# whole point of self-hosting is to share the host's warm /nix/store
# with CI. Containerising or VMing would either bind-mount the store
# (defeating isolation) or maintain a separate one (defeating the
# speedup). The upstream `services.github-runners.<name>` module
# already applies the standard systemd hardening (NoNewPrivileges,
# ProtectSystem, PrivateDevices, ...).
#
# We pin an explicit `user = "github-runner"` rather than letting the
# upstream module use DynamicUser: DynamicUser names resolve through
# nss-systemd, which works but is one more moving piece, and a real user
# with a stable UID is simpler to reason about.
#
# Each instance gets its own such user (`github-runner`,
# `github-runner-2`, ...), identical in shape: system user, own group,
# untrusted. One shared user would not work. The passwd home has to be
# the instance's own StateDirectory (see `users.users` below) and a user
# has only one home, so instance 2's actions would try to write under
# instance 1's state dir, which is read-only to it. It would also leave
# every instance's registration credentials (`.credentials`,
# `.credentials_rsaparams`, mode 0600) readable by the jobs running
# concurrently on the others.
#
# The runner is deliberately NOT in `nix.settings.trusted-users`. Nix's
# own docs are blunt about what that grants: "Adding a user to
# `trusted-users` is essentially equivalent to giving that user root
# access to the system." A trusted user can point the daemon at their own
# substituters and signing keys, set `build-users-group = ""` so builds
# run as root, disable the sandbox, or install a `post-build-hook` — so
# anything executing as the runner (a third-party action, a malicious
# workflow) would own this host outright.
#
# CI does not need it. Trust governs the ability to *override* restricted
# settings from the client, not to receive them: `experimental-features`
# comes from `modules/profiles/base.nix` via /etc/nix/nix.conf and applies
# to every user. There is no `nixConfig` block in flake.nix for
# `accept-flake-config` to accept. The one custom substituter in this repo
# (`modules/system/nix-cache.nix`, #936) points the *other* hosts at this
# store; this side of it is daemon config (`secret-key-files` signs
# whatever the daemon builds, whoever asked), so it needs no runner trust
# either. It does widen what a malicious same-repo workflow can reach: its
# build outputs are now signed with a key amos1, terra and luna trust, so
# the build job's `if:` gate protects those hosts as well as this one. If
# CI ever does need a setting, declare it system-wide in
# `nix.settings` (or, for caches specifically, `trusted-substituters` —
# a pre-approved list an untrusted user may opt into) rather than handing
# the runner blanket override rights.
#
# PR-from-fork safety lives in the workflow (`.github/workflows/check.yml`),
# not here: a fork PR can edit workflow YAML, so the `build` job is
# gated with an `if:` that requires the PR head to be in this repo.
{ inputs, ... }:
{
  # The option declarations alone, so the generated options reference
  # (modules/flake/options-reference.nix) can read them without importing
  # the runner itself, which is live on import. Hosts import
  # `github-runner`, which imports this. `key` makes the module system
  # dedupe it when a configuration imports both (as the reference fixture
  # could); without it the option would be declared twice and fail.
  flake.modules.nixos.github-runner-options = {
    key = "github-runner-options";
    imports = [
      (
        { lib, ... }:
        {
          options.myGithubRunner.instances = lib.mkOption {
            type = lib.types.ints.positive;
            default = 1;
            description = ''
              Number of ephemeral GitHub Actions runners to run on this host,
              side by side. Instance 1 is `github-runner-<host>` (runner name
              `<host>`); instance i >= 2 is `github-runner-<host>-<i>`, with its
              own user, state directory and registration. All instances share
              one PAT and the same labels. Above 1, each instance is capped
              with `MemoryMax` and a lowered `CPUWeight`, and the host's
              nix-daemon gets a lowered `CPUWeight` and a default of
              `cores = 2` (threads per build, a hint builders may honour and
              clients may override).
            '';
          };
        }
      )
    ];
  };

  flake.modules.nixos.github-runner =
    {
      config,
      hostSpec,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.myGithubRunner;
      inherit (hostSpec) hostName;

      # One record per instance. Instance 1 has no suffix, so with
      # `instances = 1` every name below is the pre-#1307 one.
      instances = map (
        i:
        let
          suffix = lib.optionalString (i > 1) "-${toString i}";
        in
        rec {
          # Runner name in the GitHub UI and the `services.github-runners`
          # attribute, from which upstream derives the unit and the
          # State/Runtime/LogsDirectory leaf.
          name = "${hostName}${suffix}";
          user = "github-runner${suffix}";
          unit = "github-runner-${name}";
          stateDir = "/var/lib/github-runner/${name}";
          auditKey = "github-runner${suffix}";
          # The one path outside its own directories this instance may
          # write (see the CI closure roots note on `systemd.tmpfiles.rules`).
          # Jobs read it from `CI_PROFILE_DIR` (`extraEnvironment`), never
          # from a copy of this literal.
          ciProfileDir = "/nix/var/nix/profiles/per-user/${user}";
        }
      ) (lib.range 1 cfg.instances);

      perInstance = f: lib.listToAttrs (map f instances);

      # Resource guard, applied only when several instances share the
      # host (instances = 1 is the measured single-runner status quo and
      # gets no guard). Measured on hpp-1 (4 cores, 32G RAM,
      # 16G swap) with one runner, 2026-12-13: the runner unit's
      # MemoryPeak was 2.33G over 7d; MemAvailable never fell below 15.3G
      # (19.6G during a `build Linux flake checks` job); swap use reached
      # 7.9G; load1 peaked at 22.7.
      #
      # - MemoryMax 6G. Measured on hpp-1 with three runners, 2026-12-14:
      #   a `checks` shard peaked at 4.4G uncapped, and under an earlier 4G
      #   cap it was pushed ~1G into swap (its state-directory audit went
      #   from 85s to 168s), with no OOM kill; build-job runners peaked at
      #   ~2.2G; MemAvailable stayed at or above 16.2G of 32G for the run.
      #   6G clears the 4.4G peak with margin and still bounds a runaway job.
      #   It bounds the runner cgroup: the job's own processes, which
      #   includes `nix eval` / `nix flake check` evaluation. Builds run in
      #   nix-daemon's cgroup and are not limited by it. A job at the limit
      #   is reclaimed into swap first (slower, as above); only if that
      #   fails is it OOM-killed inside its own cgroup, and the unit
      #   restarts (`Restart = always` below).
      # - CPUWeight 50 (systemd default 100) only matters under contention:
      #   on 4 cores with load1 at 22.7, dev apps get twice the runners'
      #   share of a saturated CPU; an idle host gives the runners all of
      #   it. Daemon builds are likewise outside this cgroup; the daemon
      #   guard below (`nix.settings.cores`) covers those.
      resourceGuard = lib.optionalAttrs (cfg.instances > 1) {
        MemoryMax = "6G";
        CPUWeight = 50;
      };
    in
    {
      imports = [ inputs.self.modules.nixos.github-runner-options ];

      config = {
        users.users = perInstance (
          r:
          lib.nameValuePair r.user {
            isSystemUser = true;
            group = r.user;
            # Home is the runner's StateDirectory leaf (writable, owned by
            # the runner user, per-instance) rather than the parent
            # `/var/lib/github-runner`. The upstream module sets
            # `ProtectSystem = "strict"`, which leaves only StateDirectory /
            # WorkingDirectory / LogsDirectory writable — actions that
            # expect `mkdir $HOME/.ssh` (webfactory/ssh-agent,
            # actions/checkout's git-credentials helper, etc.) fail with
            # ENOENT against an RO parent.
            home = r.stateDir;
          }
        );
        users.groups = perInstance (r: lib.nameValuePair r.user { });

        # CI closure roots (#1349). A job's build outputs have no GC root
        # once its ephemeral state dir is wiped, so nix-gc collects every
        # CI-built closure on its next run, however recent. The
        # `build <host>` job therefore records its toplevel as a new
        # generation of the profile `$CI_PROFILE_DIR/ci-<host>`. Nix treats
        # every link under /nix/var/nix/profiles as a GC root, and
        # `nix-collect-garbage --delete-older-than` (nix-gc, as root) prunes
        # old generations of every profile beneath it, so nix-maintenance's
        # retention ages these out with no pruning of their own. A GC run
        # deletes a generation only if it is older than 30 days, is not the
        # profile's current one and is not the newest one older than 30
        # days. That is no age cap: a generation survives until the
        # profile's next one is also older than 30 days, however long that
        # takes, and the current one survives indefinitely.
        #
        # The directory persists across ephemeral jobs, and a job can write
        # any files there, not just profile generations. A symlink into the
        # store anywhere under /nix/var/nix/profiles is a GC root, and nix-gc
        # prunes only profile generations, so a same-repo PR job can pin
        # arbitrary store paths indefinitely. That costs disk, not trust:
        # nothing executes from the directory (a non-root user's default
        # profile lives under its home, which the ephemeral wipe clears),
        # root's nix-gc only reads its links and prunes generations, and the
        # runner stays out of `trusted-users`.
        #
        # One directory per instance, owned by that instance's user: the
        # layout Nix itself uses for per-user profiles. A directory shared
        # through a common group would merge the instances' histories, but
        # the unit runs with `PrivateUsers = true`, which maps only the
        # service's own user and group into its namespace, and with
        # `UMask = 0066`, which leaves what it creates unwritable by a group.
        systemd.tmpfiles.rules = map (r: "d ${r.ciProfileDir} 0755 ${r.user} ${r.user} - -") instances;

        # Fine-grained PAT scoped to ianepreston/nixos with
        # "Administration: Read and write" (the permission GitHub
        # requires to mint runner registration tokens). The agent uses
        # the PAT to fetch fresh registration tokens itself, so we don't
        # fight the 1-hour expiry of raw registration tokens.
        #
        # One PAT serves every instance: each agent mints its own
        # registration token from it on every start, and registration
        # tokens are not bound to a runner name (upstream's own
        # `services.github-runners.<name>.count` shares one `tokenFile`
        # across its replicas the same way). No per-instance secret.
        #
        # The upstream module's ExecStartPre runs as root (via `+` prefix)
        # and copies this file into the state dir with 0666, so the sops
        # secret can stay root-owned 0400.
        sops.secrets."github_runner/pat" = {
          inherit (hostSpec) sopsFile;
          owner = "root";
          group = "root";
          mode = "0400";
          restartUnits = map (r: "${r.unit}.service") instances;
        };

        # Each runner's StateDirectory. Not preserved; see myAppStateAudit
        # in modules/system/app-state.nix. `ephemeral` below already wipes
        # it after every job for isolation (#180), but nobody has
        # re-declared it `disposable` yet.
        myAppStateAudit.exemptions = perInstance (
          r:
          lib.nameValuePair r.auditKey {
            unit = "${r.unit}.service";
            directories = [ r.stateDir ];
            disposition = "pending";
            reason = "Found by the #1024 StateDirectory audit. This module already wipes it after every job (`ephemeral`, for isolation; #180) and its old preservation entry was removed for the same reason; the owner has yet to record that as `disposable`.";
          }
        );

        services.github-runners = perInstance (
          r:
          lib.nameValuePair r.name {
            enable = true;
            url = "https://github.com/ianepreston/nixos";
            tokenFile = config.sops.secrets."github_runner/pat".path;
            inherit (r) user;
            # Re-register an existing runner of the same name on restart
            # (e.g. after `replace`-style PAT rotation or a state wipe).
            replace = true;
            # One job per runner registration: the agent de-registers and exits
            # after each job, systemd restarts it (see the `serviceOverrides`
            # note below), and it comes back as a fresh registration with a
            # wiped state directory.
            #
            # This is what stops a compromised workflow from leaving a
            # foothold in the runner's state: whatever a malicious action
            # plants in the state directories is wiped with the job. Don't
            # preserve the state dir across the impermanence wipe either. The
            # wipe does not cover this instance's CI profile directory, where
            # a job can leave any files; nothing executes from there (the CI
            # closure roots note on `systemd.tmpfiles.rules`).
            #
            # It does NOT cost us the warm /nix/store that this runner exists
            # for (#180). Ephemeral wipes the runner's own StateDirectory
            # (/var/lib/github-runner/<name>) and RuntimeDirectory
            # (/run/github-runner/<name>, which upstream already cleans on
            # every service start regardless — `# Always clean workDir` in the
            # module's service.nix). /nix/store is daemon-owned and system-wide,
            # outside both, and is never touched. The per-job cost is a fresh
            # `actions/checkout` clone plus a re-registration handshake —
            # seconds, not a rebuild.
            #
            # Requires `tokenFile` to be a PAT rather than a registration
            # token, since the agent mints a new registration on every start.
            # That is what `github_runner/pat` above is.
            ephemeral = true;
            # The CI closure roots directory (see `systemd.tmpfiles.rules`),
            # passed to every job step by the runner agent.
            extraEnvironment.CI_PROFILE_DIR = r.ciProfileDir;
            extraLabels = [
              "nixos"
              hostName
            ];
            # The module's default PATH is minimal (bash, coreutils, git,
            # tar, gz, nix, findutils, grep, sed, systemd). Workflows need:
            # - openssh: webfactory/ssh-agent invokes `ssh-agent` to load
            #   NIX_SECRETS_DEPLOY_KEY for fetching the private flake input.
            # - jq: the flake-check job pipes `nix eval --json` through it.
            # - gawk: renovate-hashes.yml's scripts/regen-fetch-hashes.sh
            #   parses fetchFromGitHub blocks with awk; without it the script
            #   no-ops while reporting success (#773).
            # - diffutils, curl: renovate-hashes.yml's HA requirement
            #   reconciler (and its self-test) need `cmp` and `curl`; without
            #   them the job dies on its first step on every Renovate branch
            #   (#866).
            extraPackages = [
              pkgs.openssh
              pkgs.jq
              pkgs.gawk
              pkgs.diffutils
              pkgs.curl
            ];
            # Upstream ties the restart policy to `ephemeral`:
            #
            #   Restart = if cfg.ephemeral then "on-success" else "no";
            #
            # which is correct for the success path above and leaves the
            # failure path with no recovery at all: a hung registration call
            # to api.github.com gets ExecStartPre killed at the 90s
            # DefaultTimeoutStartSec, the unit latches `failed`, and CI stays
            # dead until someone starts it by hand (#736).
            #
            # `Restart` is a plain assignment inside upstream's `mkMerge`
            # list and `serviceOverrides` merges last but at the same
            # priority, so a plain value here is an eval conflict rather
            # than an override. mkForce is required.
            #
            # RestartSec and the start limit stay at their defaults
            # (RestartUSec=100ms, StartLimitBurst=5 per
            # StartLimitIntervalUSec=10s). The consequence, measured on
            # hpp-1 by blocking the runner's egress to api.github.com:
            #
            # - Slow hang (egress DROPped): each attempt
            #   burns the full 90s start timeout, so attempts are 90s apart
            #   and the 10s window never accumulates. Observed 8 restarts
            #   over 12m, `activating` throughout, never `failed`; the unit
            #   registered and went `active` 8s after egress was restored,
            #   with no human action.
            # - Fast fail (egress REJECTed, i.e. a revoked PAT or a 4xx):
            #   `config.sh` still takes ~4s per attempt even on an instant
            #   connection-refused, so the loop peaks at 3 starts in a
            #   rolling 10s window against a burst of 5. The start limit is
            #   therefore NOT reachable: observed 62 restarts over 7m, never
            #   `failed`. The unit retries indefinitely here too.
            #
            # So this unit never latches `failed` under either shape, and
            # SystemdUnitFailed will essentially never fire for it — the
            # liveness rule below is the real detector. That is the accepted
            # trade: an unbounded retry against GitHub (~13 attempts/minute,
            # with a human paged at 15m) in exchange for a runner that
            # recovers by itself the instant the fault clears.
            #
            # Do NOT widen StartLimitIntervalSec to make either path reach
            # `failed`. systemd's rate limiting counts *every* start,
            # including the ~96/day successful ephemeral re-registrations,
            # and widening it reintroduces the latch-off above — a transient
            # fault leaving the unit off until someone starts it by hand. Measured 7d on hpp-1 (694 normal starts): minimum gap
            # 20s, p05 23s, median 62s, and max starts per rolling window of
            # 1 (10s) / 2 (30s) / 3 (60s) / 5 (120s). A 60s window with
            # burst 6 would separate normal (3) from fast-fail (11) cleanly
            # if that trade is ever wanted; it is deliberately not taken.
            #
            # Upstream's `RestartForceExitStatus = [ 2 ]` becomes a no-op
            # under `always` — every exit status restarts already. Left in
            # place rather than cleared, since it costs nothing and reverts
            # cleanly if this override is ever dropped.
            #
            # ReadWritePaths opens this instance's CI profile directory (the
            # CI closure roots note on `systemd.tmpfiles.rules`) through
            # `ProtectSystem = "strict"`, and nothing else. The `-` prefix
            # lets the unit start while the directory does not exist yet.
            # That happens only on the switch that first adds the tmpfiles
            # rule: at boot tmpfiles runs before any service, but a switch
            # may restart this unit before applying the new rule. The
            # directory then shows read-only in the unit's namespace, so
            # this instance's next job fails its root step. The ephemeral
            # restart after that job rebuilds the namespace with the
            # directory writable, and a rerun of the failed job passes. The
            # step does not turn a failed write into a warning, since that
            # would hide a permanent break too.
            serviceOverrides = {
              Restart = lib.mkForce "always";
              ReadWritePaths = [ "-${r.ciProfileDir}" ];
            }
            // resourceGuard;
          }
        );

        # Daemon guard, under the same condition as `resourceGuard`: builds
        # run in nix-daemon.service's cgroup, which the runner caps never
        # reach. Measured on hpp-1 with three runners in run 49288251716
        # (cold store, 2026-12-14): every build was local (hpp-1 has no
        # `builders`), and amos1's CUDA llama-cpp and terra's basalt and
        # moonshine compiled side by side for about 19 minutes, each with
        # NIX_BUILD_CORES = 4 (`cores = 0`), on 4 cores. CPU was 97% busy,
        # load1 averaged 11.5 and CPU pressure (some) averaged 72%.
        #
        # - `cores = 2` is the default thread count per build: Nix passes it
        #   as NIX_BUILD_CORES and each builder decides whether to honour it.
        #   It is a hint, not a bound: any client, trusted or not, can
        #   override it with `--cores`. For the measured builds it is
        #   expected to halve their threads (12 to 6 while all three
        #   overlap) at little cost to throughput in that phase, since they
        #   share 4 cores either way, and to leave a build running alone on
        #   an idle host about half the cores. Both are expectations for
        #   live validation to confirm, not guarantees.
        # - `max-jobs` stays at its default (the core count). It bounds the
        #   builds of one daemon client (one `nix build`), not the daemon's
        #   total, so it cannot cap three runners together. Lowering it would
        #   queue a job's small derivations behind its heavy ones: the terra
        #   job built 194 derivations, two of which held a slot for over 20
        #   minutes.
        # - `CPUWeight = 50` matches the runner units, and is the part no
        #   client can override. Under contention a dev service in
        #   system.slice (weight 100) gets twice the share of the whole
        #   daemon cgroup, all its builds together; idle CPU still goes to
        #   builds. Containers sit in machine.slice, which competes with
        #   system.slice as a whole.
        #
        # Neither setting enters a derivation, so derivation hashes and store
        # paths are unchanged, outputs already in the store keep their
        # signatures, and nix-cache's signing configuration is unchanged. A
        # non-reproducible derivation rebuilt with different parallelism can
        # produce different bytes, and so a different signed NAR hash.
        nix.settings.cores = lib.mkIf (cfg.instances > 1) 2;
        systemd.services.nix-daemon.serviceConfig.CPUWeight = lib.mkIf (cfg.instances > 1) 50;

        # Keyed off the hostname rather than hardcoded, so it follows the
        # module to another host exactly like the unit names do. Entries
        # omit the `.service` suffix (modules/system/observability-options.nix).
        myObservability.monitoredSystemdUnits = map (r: r.unit) instances;

        myObservability.metricRuleGroups.github-runner.groups = [
          {
            name = "github-runner";
            # One rule per instance, all named GithubRunnerDown: each
            # matches exactly one unit, so any one instance being down fires
            # its own alert, carrying that unit in its `name` label and in
            # the description. An aggregate over all instances would hide one
            # dead runner behind the others.
            rules = map (r: {
              # The one rule that has to work, because under
              # `Restart=always` this unit never reaches `failed` (see
              # the serviceOverrides note above) and so
              # SystemdUnitFailed never fires for it.
              #
              # Phrased as absence of `active` rather than presence of
              # `activating`, for two reasons:
              #
              # 1. It is immune to sampling gaps. A retry loop is not
              #    `activating` for ~0.23s per cycle while systemd
              #    schedules the restart — 3.45% duty in the fast-fail
              #    shape, which gives a ~50% chance that one 30s scrape
              #    inside any 10m window lands in a gap and resets a
              #    `for:` timer on an instantaneous `activating == 1`.
              #    `max_over_time` over the window cannot be reset that
              #    way.
              # 2. It covers every failure shape with one expression —
              #    slow hang, fast-fail loop, latched `failed`,
              #    `inactive`, or stopped — rather than one rule per
              #    shape.
              #
              # No false positives: a healthy runner is `active` the
              # whole time it sits in "Listening for Jobs" and while it
              # runs a job, and is non-`active` only for the ~20-25s of
              # each registration. 15m of no `active` sample at all does
              # not occur in normal operation at any CI volume.
              alert = "GithubRunnerDown";
              expr = ''max_over_time(node_systemd_unit_state{name="${r.unit}.service",state="active"}[15m]) == 0'';
              for = "0m";
              labels.severity = "warning";
              annotations = {
                summary = "GitHub Actions runner down on {{ $labels.instance }}";
                description = "${r.unit}.service has not been active at any point in 15m — it is stuck retrying registration against api.github.com, or stopped. Self-hosted CI jobs will sit queued; GitHub holds them 24h before dropping them.";
              };
            }) instances;
          }
        ];
      };
    };
}
