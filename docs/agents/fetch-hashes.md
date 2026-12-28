# Fetch hashes are regenerated in CI

The procedure, the rationale (#625, #936) and the list of build-derived
markers live in the [fetch hashes runbook](../runbooks/fetch-hashes.md). The
rules an agent must follow:

- **Never hand-maintain a fixed-output hash.** A stale `hash` doesn't fail the
  build; nix finds the old path in a warm store and silently builds the old
  source. After editing any `version`/`tag`/`rev` pin, run `task hashes` (or
  `task hashes -- --check` to only report).
- **Use literal `fetchFromGitHub` owner, repo and rev/tag strings.** The
  scanner cannot evaluate Nix interpolation without a flake attribute path.
  Interpolated values and prefetch/hash-conversion failures produce per-block
  errors; scanning continues and both modes exit nonzero if any block failed
  verification. `--check` also exits nonzero for stale hashes.
- **A new hash only a build can reveal** (`cargoHash`, `npmDepsHash`, vendored
  trees, coding-sandbox bundle sources) needs a `# regen-hash: <flake attr>`
  comment on the line directly above the `hash`, naming an attribute the
  script can build. Add it to the runbook's marker table.
- **Don't trust a host to notice.** Hosts substitute from hpp-1's store, so a
  stale hash never fails there either.
- **Docker updates are batched.** Patches and initial digest pins share a
  daily batch and automerge after green CI; digest refreshes have a separate
  daily batch for manual review. Major and minor updates stay individual.
  Mylar3's version filter still applies; Caddy-matching images stay outside
  the batches for review. The 00:00–04:00 UTC schedule gates branch creation;
  existing branches may update outside it, and green PRs can automerge at any
  time. One failing image holds its batch: find it in the failing job log,
  then drop it from the batch or pin it.
- **Leave the deliberately manual pins alone** (`fetchPypi` pins other than
  blueair-api, which the reconciler updates from the HA component manifest, and
  the `automerge: false` caddy and HA-component rules); the runbook says why.
