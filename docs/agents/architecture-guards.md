# Mechanical architecture guards

Which items of the [anti-pattern checklist](architecture.md#anti-pattern-checklist)
and [swap sweep](architecture.md#engineapp-swap-sweep) a check enforces, and
which stay review judgement. A guard is enabled only where a measurement of
the tree showed its false positives are few and each one has a principled
rule or a reviewed exception; a broad regex never gates CI unmeasured. The
evaluation basis below was measured at `acbb214`; re-measure before changing a
decision.

## Enabled: `option-refs`

`scripts/option-refs.py` (the `option-refs` pre-commit hook, run whole-tree by
`task check`; fixtures in `scripts/option-refs-test.py`, run by
`checks.option-refs`) fails on a `my*` option path in tracked Markdown,
`Taskfile.yaml` or `taskfiles/*.yaml` that the generated
[option reference](../reference/options.md) does not document. It covers the
prose and `nix eval` side of a rename or retirement; Nix code naming a missing
option already fails evaluation.

A path resolves when it is a documented option, a prefix of one, or continues
past a documented option with no documented children (an attribute of the
option's value, e.g. `myVibes.agentPackages.opencode`). `<name>`, `"quoted"`
and `*` segments match any one segment. A top-level surface absent from the
reference is outside its coverage and is skipped while a tracked `.nix` file
still names it; otherwise it fails as retired.

**Owner and exceptions.** The known-path set is whatever
`modules/flake/options-reference.nix` renders, kept fresh by the
`options-reference` flake check; widen coverage there, not in the guard. A
reference that can't resolve legitimately gets an entry with its reason in
`EXCEPTIONS` in `scripts/option-refs.py`, added in the change that needs it
so review sees it. The one entry is the `myThing` placeholder in the issue
template.

**What it cannot show:**

- options of a surface outside the reference (the flake-level
  `myHostInventory`), beyond the surface's name still existing;
- options declared only by modules neither reference fixture imports (see
  [option reference scope](../README.md#option-reference-scope));
- a wrong key below a leaf option or in a wildcard position
  (`myAppState.backupPath` reads as an app named `backupPath`);
- references in `.nix` comments or in `scripts/` (measured: all resolve
  apart from test fixtures);
- whether a correct reference should read the shared contract instead of an
  engine-specific surface — that stays the swap-sweep judgement.

**Basis.** The scan covers 99 distinct references (208 uses) in 67 Markdown
files plus the Taskfiles. A plain lookup against the reference misreads four
references of three shapes: value attributes of a leaf option, a surface the
reference does not cover, and a placeholder; the resolution rules and the one
exception handle them, so the tree and every commit since the reference
covered every surface pass. The fixtures include real option paths absent from
the reference, which the guard rejects.

## Enabled: plain reverse proxy in raw route text

An assertion in `modules/system/caddy.nix` (and the forward-auth generator,
`modules/apps/_authentik/forward-auth-route.nix`) fails evaluation when a
`myCaddy.apps.<app>.routeConfig` or `myAuthentik.forwardAuthApps.<app>.proxyConfig`
is, with comments and whitespace removed, a single `reverse_proxy <target>`,
optionally after a `*` matcher, with an empty block, or as a block holding only
`to <target>`. The target is any one whitespace-free token, placeholders and
brackets included, or one quoted string. This is checklist item 1 for routes,
whose typed form is `upstream`. A path or named matcher, several upstreams or
any other directive passes, since the typed fields may not express it.
`checks.caddy-routes` holds the rejected and accepted fixtures;
`checks.caddy-routes-composition` evaluates tests-server plus the
route consumers its profiles leave out (bambuddy, which no host imports;
omada, prod-only on amos1; Omnigent, enabled on hpp-1 and amos1), so a route
no evaluated host renders is checked too.

**What it cannot show:** a raw body whose block holds only directives the
typed fields express (`reverse_proxy x { flush_interval -1 }`); review asks
for `upstream` there.

**Basis.** Every plain proxy in the tree uses `upstream`; the raw bodies left
are sparkyfitness's multi-handle route and the generated forward-auth gates,
none of which match, so hpp-1, amos1 and tests-server evaluate clean.

## Not enabled

### Host and CIDR literals outside `hostSpecs` (checklist item 2)

**Deferred.** An IPv4/CIDR regex over tracked `.nix` outside `hostSpecs/`
hits 190 times: 120 loopback, 18 `0.0.0.0` binds, 6 version strings, 9
fixtures or documentation-range examples, 17 comments, and 20 code literals.
`*.ipreston.net` names add 24 hits (18 in code). The code literals are real
copied facts — the router, NAS, switch and AP addresses (#1274), the Podman
bridge subnet (#1277), firewall source CIDRs (#1279), LLM URLs (#1292) — or
genuine policy (tailscale advertised routes, the coding-sandbox domain
allowlist). A gate now needs about 38 allowlist entries that would freeze the
debt those issues remove. Revisit after #1274 and #1277: the precise guard is
value-driven by the contract owner (rule 4 — the published contract's own
values must not reappear as literals elsewhere), not a broad literal regex.

### App names in `modules/system` renderers (checklist item 4)

**Deferred until the migrations land.** The 48 `modules/apps/*.nix` names
match 226 times as words under `modules/system/`: 62 are the generic word
`llm`, 39 the deliberate `myAuthentik` co-location, about 93 comments, and the
rest option-description examples or app-specific code. The code is the known
debt: Gatus rules and scrape job in `victoriametrics.nix` (#1271), the Gatus
access-log filter in `caddy.nix` (#1284), the Omada SNMP module and AP targets
(#1274). After those merge, seed a deny-list with only the migrated names,
scoped to non-comment code in the renderers, with reviewed exceptions.

### Embedded-script size and branches (rule 5)

**Deferred; no gate yet, revisit condition met.** The `acbb214` scan of
indented strings handed to `writeShellScript*`, `writeShellApplication`'s
`text`, systemd `script` / `preStart`, firewall `extraCommands` and build
phases finds 50; 16 meet rule 5's trigger (a branch or loop, or more than ten
executable lines). Four are false positives (Lua and `.bashrc` dotfile
`text`, two flake-check test stubs) and three are four-line conditionals or a
readiness `until` loop (two of them the permission sweeps #1280 owns). The
other nine (largest 43 lines) live in colocated `_<owner>/*.sh` files read
with `builtins.readFile`, where the `shellcheck` and `shfmt` hooks lint them
(#1449). Every `writePython3` program already reads its source from a file.
A gate would start from a seven-entry baseline (the four false positives and
the three short scripts). Next step: re-measure, then decide on a gate scoped
to the script builders and systemd `script` outside
`modules/flake/checks-*.nix`, excluding `home.file`/`xdg.configFile` text.

### Pull request template

**Rejected.** Agent workflows run `gh pr create` non-interactively, which
needs `--body` or `--body-file` and so never applies a template, and the
resolve-issue self-review
already walks the anti-pattern checklist and swap sweep; a template would
reach only web-UI PRs and duplicate that list.
