---
name: llm-eval
description: Evaluate a local-LLM candidate against the incumbent for one alias on one host — serve it as a temporary peer, run the tier-0 gates and tier-1 private fixtures, compare, post a sanitized verdict on its llm-candidate issue, then open the adopt/drop PR. Use when asked to evaluate/test/benchmark a candidate model ("evaluate #966", "is this GGUF better than text on terra", "/llm-eval 966").
---

# Evaluate an LLM candidate

Argument: an `llm-candidate` issue number (filed by the `model-radar` skill),
or an explicit host + alias + `<repo>:<tag>` when there's no issue yet. If an
issue covers several targets (#966 is terra `text` *and* `code`), evaluate
one target at a time: **the unit of decision is one alias on one host**, the
candidate is the challenger, and whatever serves the alias now is the
incumbent.

The skill sequences the work and holds the judgement calls. The scripts do
the measuring, scoring and rendering, so don't reimplement any of it here.
Before starting, read:

- `skills/_shared/host-access.md`: bounded SSH preflight, operator handoff,
  and the deploy recipe. `AGENTS.md` **Authorization** says what needs approval.
- The engine README for the host's engine (section 1 says how to tell
  which): the *Evaluation* section of `modules/system/_llama-cpp/README.md`
  (the contract and fixtures design, which both engines share) and, for a
  Basalt host, *The published contract* in `modules/system/_basalt/README.md`
  (how Basalt maps its sizing into that contract). The contract itself is
  `modules/system/_inference/README.md`. Then read the runbook's
  [Evaluating a model](../../docs/runbooks/local-llm.md#evaluating-a-model)
  section (the task reference).
- The private fixtures checkout's `README.md` (see its location below):
  which features target which alias.

## The privacy rule, in one place

Keep source documents, request bodies, prompts, expected values and raw
responses from the private fixtures checkout out of this repo, its issues and
its PRs. **That includes the run directories under `results/` and the
plain `task llm:eval:compare` output.** Its failed-check labels
(`tags:must:<name>`) carry expected values. Allowed in public: fixture IDs
(`paperless-classify/energuide-report`), the fixtures commit hash, scores,
per-field rule-kind failures, speed, and the verdict.

Two mechanical guards exist, and anything GitHub-bound goes through both:

- `task llm:eval:compare … PUBLIC=true` renders the redacted comparison.
- `task llm:eval:audit FILE=<draft>` fails if the draft names any expected
  value, under any spelling the scorer would accept. Run it on the final
  comment or PR body, including any prose you wrote around the tables.
  Prose is exactly where `PUBLIC=true` can't help. In prose, refer to cases
  only by their full `<feature>/<case>` ID. A bare case name isn't masked,
  so it can trip the audit.

**From a worktree, pass `FIXTURES=<absolute path>` to `llm:eval` and
`llm:eval:audit`.** Their default `../nix-eval-fixtures` resolves against
the worktree and finds nothing. `llm:eval` then skips with a warning and
`llm:eval:audit` refuses to run. Neither of those results means the step
passed.

Gate output (`task llm:gate`) is synthetic and public as printed.

## Stages

Each stage is a separate tier with its own task. Run them in order. A
failing stage ends the evaluation, and its failure becomes the verdict.

| stage | tier | task | needs fixtures | status |
| --- | --- | --- | --- | --- |
| [Gates](#3-tier-0-gates) | 0 | `task llm:gate` | no | available |
| [Replay](#4-tier-1-replay) | 1 | `task llm:eval` + `llm:eval:compare` | yes | available |
| [Agentic coding](#5-tier-2-agentic-coding) | 2 | `task llm:agent-eval` + `llm:agent-eval:report` | yes | available |
| [Blinded pairwise review](#6-tier-3-blinded-pairwise-review) | 3 | `task llm:pairwise` + `llm:pairwise:review` (the user) + `llm:pairwise:report` | yes | available |

Adding a tier means adding a row and a numbered section between *Replay* and
*Verdict*. Use the same shape: what it runs, how to tell a pass from a fail,
and what of its output is public. Sections 1, 2 and 7–9 stay tier-agnostic.

## 1. Read the candidate

```sh
gh issue view <N> --comments
```

Pull out:

- the exact router name (`<repo>:<tag>`, the GGUF the radar found). On a
  Basalt host the peer serves that model's Basalt pack instead (section 2).
- host and alias
- the radar disposition. `manual-review` means its fit is unproven, not
  that it was approved.
- any decision rule the issue states

The issue's own rule wins over the default in section 7. Also check whether
an earlier evaluation already posted a verdict on it, and whether the issue
asks for work this skill doesn't do. #966's residency sweep, `llama-bench`
throughput and KLD are examples. Say which parts are out of scope rather
than skipping them silently.

Then read the alias's target off the contract, which the gates enforce:

```sh
scripts/llm-host-attr.sh <host> evalTargets --json
```

The helper reads whichever engine the host enables (Basalt or llama-cpp), so
the same command works on every LLM host. On a Basalt host the export also
carries `engine = "basalt"`; the `targets` shape is the same on both.

Then read which engine serves the host. Serving the candidate (section 2)
and the stop condition depend on it:

```sh
scripts/llm-host-attr.sh <host> engine   # prints basalt or llama-cpp
```

The `task llm:*` commands default to `HOST=terra`, which runs Basalt
(`llm-host-attr.sh terra engine` prints `basalt`); amos1 runs llama.cpp.
Pass `HOST=` explicitly on every command so the host, and with it the
engine, is never implicit.

## 2. Preflight and serve

Check the requirements for live evaluation before serving the candidate:

- When running the gates or replay from another machine, use the bounded
  master and hostname checks in host-access for the evaluation host's SSH
  alias. Both tasks forward through that alias's existing master. On the
  evaluation host itself they connect to loopback. Both paths require
  operator access to the API key file via `sudo`.
- Resolve the fixtures checkout to an absolute path (usually
  `../nix-eval-fixtures` from the primary checkout). Verify it is present and
  clean with `git -C "$fixtures_path" status --short` and use that path for the
  fixtures commands below. Tier 1 skips when the checkout is absent.
- Find the cases for the alias with
  `grep -l 'alias = "<alias>"' "$fixtures_path"/*/*/meta.toml`.
  If there are no cases, tell the user during preflight that Tier 1 has no
  evidence for the alias and that a gates-only verdict has less evidence.
  Coding tasks list their aliases instead:
  `grep -l '"<alias>"' "$fixtures_path"/coding/*/meta.toml`.

If host access is unavailable, continue independent preparation such as
inspecting the issue, target config and fixtures. Defer serving and live
measurements. Report the unmet prerequisite and the commands still needed
for the affected stages. Skipped or deferred stages supply no evidence for
a verdict.

**Serve the candidate as a temporary peer.** Work on a branch in a
throwaway worktree (the `resolve-issue` worktree rules apply). Add one
entry to the host engine's model list with its own alias, `<alias>-next`,
sized for what the *target* needs, not the candidate's maximum. Leave the
incumbent's alias where it is. The entry's shape depends on the engine
`llm-host-attr.sh <host> engine` printed:

- **llama-cpp** (amos1): a `myLlamaCpp.models."<repo>:<tag>"` entry in
  `modules/hosts/<host>.nix` with the context, KV types and offload the
  target needs:

  ```nix
  myLlamaCpp.models."<repo>:<tag>" = {
    aliases = [ "<alias>-next" ];
    ctxSize = <target contextTokens>;
    cacheTypeK = "<KV type>";
    cacheTypeV = "<KV type>";
    # nCpuMoeLayers = <n>;  # MoE offload, when the weights don't fit
  };
  ```

- **basalt** (terra): Basalt serves packs, not GGUFs. A
  `myBasalt.models.<pack>` entry, keyed by the pack's file name without
  `.basalt`, needs a published pack for the candidate in a Hugging Face
  repository, pinned by `revision` (full commit), `sha256` (the LFS object
  id) and `size`; `https://huggingface.co/api/models/<repo>?blobs=true`
  lists both of the latter. `architecture` must be one the pinned Basalt
  supports (the option's enum in `modules/system/_basalt/nixos.nix`); the
  package compiles exactly the architectures the host's entries name, so a
  peer whose architecture no other entry uses rebuilds Basalt locally
  (CUDA, long). Set `maxContext` to the target's context and a `kv` format
  the model accepts; `vision = true` for an image target:

  ```nix
  myBasalt.models.<pack> = {
    architecture = "<id>";
    hfRepo = "<org>/<repo>";
    revision = "<40-hex commit>";
    sha256 = "<LFS oid>";
    size = <bytes>;
    aliases = [ "<alias>-next" ];
    maxContext = <target contextTokens>;
    kv = "<fp16|int8|fp8>";
  };
  ```

  A wrong `sha256` or `size` fails `basalt-packs.service`, which
  `basalt.service` requires, so the whole server stays down, incumbent
  included, until the pin is fixed or reverted.

**Deploying it needs the user's grant for that host.** terra is a
workstation and amos1 is prod (host-access), so under `AGENTS.md`
**Authorization** the user names the host and action; the `hpp-1` workflow
exception does not apply to this skill. A grant covers its stated scope (for
example deploying and reverting this candidate on that host for this
evaluation): reuse it rather than asking per switch, and ask again only for
another host or an action it does not cover. Mention two side effects when
you ask:

- **Production traffic.** Both engines hold one model at a time
  (llama.cpp's `--models-max 1`; Basalt restarts its engine to swap), so
  loading the candidate unloads whatever the apps are using. On amos1 that
  is the production `text`/`vision` model; on terra it is the `text`/`code`
  or `vision` model the apps and agents call. The apps take a reload on
  their next request.
- **The overnight revert.** Both hosts run `system.autoUpgrade` from
  `main` at 04:40. A peer deployed from a branch is reverted overnight, so
  finish the eval the same day or plan to redeploy. This is also the safety
  net: an abandoned peer cleans itself up.

Run `task ssh:preflight HOST=<host>` for the standard deployment or the
matching helper preflight in host-access for custom options. Once it passes
and the user has authorized the host and action, use `task deploy:<host>`
for the standard deployment. It enforces the host and closure identity
assertions. Then:

```sh
task llm:models:fetch HOST=<host>
```

On llama-cpp this sends each configured model a one-token request, which
downloads and loads it. On Basalt it re-runs `basalt-packs.service`, which
downloads and verifies the packs but loads nothing; the first gate request
in section 3 is the load.

**Stop** when the candidate can't be served at the engine's pinned
version. Record the reason on the issue and stop; the fix is its own PR:

- **llama-cpp:** a tag that doesn't load at the deployed llama.cpp build.
  The fix is a scoped llama-cpp bump (`docs/agents/fetch-hashes.md`).
- **basalt:** no Basalt pack is published for the candidate, or its
  architecture isn't in the pinned Basalt's `architecture` enum. Both
  surface while writing the peer entry, so stop there, before deploying.
  The first needs upstream to publish a pack; the second needs a scoped
  Basalt bump (the pinned `fetchFromGitHub` in
  `modules/system/_basalt/package.nix`, `docs/agents/fetch-hashes.md`)
  that supports the architecture, with its id added to the enum. A pack
  whose download fails verification is a pin to correct, not a stop. A
  pack that fails to load at the first gate request stops the evaluation
  on the same terms as llama.cpp's.

## 3. Tier 0: gates

Gate the challenger and the incumbent with the same command, so a host-side
regression isn't blamed on the candidate:

```sh
task llm:gate HOST=<host> ALIAS=<alias> MODEL=<alias>-next JSON=<scratch>/gate-next.json
task llm:gate HOST=<host> ALIAS=<alias> JSON=<scratch>/gate-incumbent.json
```

Both print a markdown table and exit non-zero on any failed gate.

- **Pass:** the challenger passes every gate. If the incumbent also fails a
  gate, report that as a separate finding and keep going.
- **Fail on `context` or `vram`:** this can be the serving config rather
  than the model. Retuning and re-gating is legitimate, but record every
  attempt for the verdict. On llama-cpp the levers are `nCpuMoeLayers` and a
  smaller KV type the target allows. On Basalt the engine places experts
  itself, so the lever is a smaller `kv` format the model accepts. Don't
  lower the context (`ctxSize`, `maxContext`) below the target to make it
  fit: the gate measures against the target on purpose.
- **Any other failure** (tool-call, round trip, modalities, image) is a
  verdict, not something to tune. Go to section 7.

## 4. Tier 1: replay

Run both models in one session, back to back, with the same fixtures commit.
Don't reuse an older incumbent run: the engine version (the llama.cpp
build, or the pinned Basalt revision and pack), fixtures and scorer all
move.

```sh
task llm:eval HOST=<host> MODEL=<alias>-next ALIAS=<alias> TRIALS=3 FIXTURES="$fixtures_path"
task llm:eval HOST=<host> MODEL=<alias> ALIAS=<alias> TRIALS=3 FIXTURES="$fixtures_path"
```

`ALIAS=` limits the replay to the cases whose `meta.toml` targets that
alias. Use the same filter for both runs: `compare` warns when the case sets
differ, because the totals then have different denominators. `TRIALS=3` is
the floor, since per-case spread is about ±3 checks out of 40. Each run
prints its run directory when it runs. If either replay is skipped or
deferred, report the missing evidence and resume the paired run when the
prerequisites are met. Then:

```sh
task llm:eval:compare RUNS="<next run dir> <incumbent run dir>"
task llm:eval:compare RUNS="<next run dir> <incumbent run dir>" PUBLIC=true
```

Read the private one to understand the failures, and only *quote* the public
one. Commit the run directories in the fixtures checkout at `$fixtures_path`
with a message naming the candidate issue. Pushing that private repo is the
user's call.

A trial that ends with `finish_reason=length` is a real failure, usually a
reasoning model that ran out of context. Don't re-run until it goes away.

Score thinking off and on as separate paired runs when the model supports
the thinking toggle. For the off pair, use:

```sh
task llm:eval HOST=<host> MODEL=<alias>-next ALIAS=<alias> TRIALS=3 FIXTURES="$fixtures_path" REQUEST_EXTRA='{"chat_template_kwargs":{"enable_thinking":false}}'
task llm:eval HOST=<host> MODEL=<alias> ALIAS=<alias> TRIALS=3 FIXTURES="$fixtures_path" REQUEST_EXTRA='{"chat_template_kwargs":{"enable_thinking":false}}'
```

Use `true` for an explicit thinking-on pair, or the default runs when the
model thinks by default. Compare and report both settings; thinking-off
results do not erase default-run failures. The runbook's
[task reference](../../docs/runbooks/local-llm.md#evaluating-a-model)
defines `REQUEST_EXTRA` merge rules and result labels.

## 5. Tier 2: agentic coding

Only for aliases that coding tasks target (`code` and `text`). pi attempts
each private task in a scratch workspace, and the task's hidden grader
decides pass or fail. The verdict always uses pi, the default `AGENT`, so
verdicts stay comparable over time; tier 2 can also drive opencode
(`AGENT=opencode`, #1189), but run that only when the operator asks for both
harnesses, as a separate run reported beside the pi one. Run both models as one matrix, so they share the
fixtures commit, engine version and pi version, and the interleaved order
spreads host conditions evenly:

```sh
task llm:agent-eval HOST=<host> ALIAS=<alias> MODELS="<alias>-next <alias>" FIXTURES="$fixtures_path"
```

Before the first sweep after a task was added or edited, run
`task llm:agent-eval:validate FIXTURES="$fixtures_path"`. A task whose grader
doesn't fail on its seed and pass on its reference commit is a broken task,
not evidence. The sweep runs pi inside a coding-sandbox VM on the machine you
invoke it from, so that machine needs KVM and the `sandbox` launcher (`terra`
and `luna`); `sandbox doctor` checks both. `SANDBOX=0` runs pi on the host as
you instead (see the runbook for what each path does and doesn't isolate). It
takes hours. If it is interrupted, finish it with `RESUME=<run dir>`, with the
same `SANDBOX` setting, rather than starting over.
Then:

```sh
task llm:agent-eval:report RUNS="<run dir>"
```

The report is public as printed: task IDs, pass counts and timings. The run
directory isn't. Its patches, traces and grader logs are private fixture
material, like tier 1's responses. Commit it in the fixtures checkout
alongside the tier-1 runs.

- Compare pass counts per task and in total. The task set mixes trivial and
  hard tasks on purpose, so expect both models to pass the easy ones and,
  for now, fail some hard ones. The spread in between is what discriminates.
- `err` cells are harness or endpoint failures, not model failures: the
  model never answered (pi failed first, or every reply was a provider
  error). Resume to re-run them, and don't count them either way.
- A timeout is a fail: the grader still ran on whatever the agent left.
  Read the private trace before calling it a model problem. A model that
  loops on one tool call is a finding, but an endpoint that stalled is not.

## 6. Tier 3: blinded pairwise review

For aliases that pairwise cases target (find them with
`grep -l 'alias = "<alias>"' "$fixtures_path"/pairwise/*/*/meta.toml`). It
covers what tiers 1 and 2 can't score: conversation quality, summary and
tagging prose, and schema adherence. **A person is the judge, not you and not
another model.** Generate the responses:

```sh
task llm:pairwise HOST=<host> ALIAS=<alias> MODEL=<alias>-next FIXTURES="$fixtures_path"
```

It prints the run directory. Then hand over to the user: they run
`task llm:pairwise:review RUN=<run dir> FIXTURES="$fixtures_path"` in their
own terminal. Until the report has run:

- Never answer review prompts or feed it input. It refuses piped input for
  that reason.
- Don't open the run's `mapping.json`, and don't describe, summarize or
  compare the responses to the user. Either one unblinds the review.
- A rubric or prompt edit invalidates the run. Review refuses afterwards, so
  generate a new run.

When the user says the review is done:

```sh
task llm:pairwise:report RUNS="<run dir>"
```

It refuses while any presentation lacks a decision, and keeps the mapping
hidden until then. The report is public as printed: case IDs, rubric check
IDs and win/tie counts. The run directory isn't. Its responses and decisions
are private fixture material. Commit it in the fixtures checkout alongside
the other runs.

- A check counts for a model only when the reviewer picked it in both
  swapped showings. `split` means the two showings disagreed, so the check
  counts as a tie. Many splits mean the pair was too close to call or the
  rubric is ambiguous. That is a finding about the rubric, not a reason to
  redo decisions until they agree.
- The case set is small and the judge is one person, so this is the least
  certain tier. Use it to break a tie from the lower tiers and to catch a
  prose or schema regression they can't see. It doesn't overrule a
  tier-1 or tier-2 result.

## 7. Verdict

Weigh the evidence and recommend one of the four outcomes below. **The user
decides.** Wait for their answer before posting or changing anything.

| verdict | when (default rule; the issue's own rule wins) |
| --- | --- |
| **adopt** | Passes every gate, and its tier-1 total beats the incumbent's by more than trial noise without losing tier 2 (where the alias has coding tasks), or the reverse. Or it ties on score but is clearly faster or frees VRAM the host needs. |
| **peer** | Passes the gates, and is better on some features or tasks and worse on others, or tied with a different trade-off worth keeping on hand. Keep it under its own alias. |
| **reject** | Fails a gate not caused by serving config, or scores below the incumbent. |
| **defer** | Blocked: needs an engine change (a llama.cpp bump; for Basalt, a published pack or a Basalt bump for its architecture), or has no tier-1 cases or coding tasks for this alias and the gates alone can't decide. |

Treat a tier-1 difference inside the ±3-checks-per-case spread as a tie. For
tier 2, treat a difference of one task as a tie at `TRIALS=1`: there is no
measured spread yet. For tier 3, treat a difference of one case as a tie.
Where the lower tiers tie, a tier-3 win beyond that can make the case for
adopt, and a tier-3 loss beyond it argues for peer or reject. A tie leaves
the incumbent in place unless speed or residency makes the case.

## 8. Post the verdict

Draft the comment in the scratchpad. Use the shape below, and stick to the
facts the stages produced:

```markdown
## Evaluation: <host> `<alias>` — <verdict>

- Challenger `<alias>-next` = `<repo>:<tag>` (Basalt: `<pack>`); incumbent = `<resolved id>`
- <engine version>; fixtures `<commit>`; <date>

### Tier 0
<both gate tables, as printed>

### Tier 1
<the PUBLIC=true compare output>

### Tier 2
<the llm:agent-eval:report output, when the alias has coding tasks>

### Tier 3
<the llm:pairwise:report output, when the alias has pairwise cases>

### Verdict
<two to five sentences: the deciding numbers and the trade-off>
```

`<engine version>` names what served both models: `llama.cpp <build>` on a
llama-cpp host, or `Basalt <version> (<commit>)` from
`modules/system/_basalt/package.nix` plus the challenger pack's
`<hfRepo>@<revision>` on a Basalt host.

Then run `task llm:eval:audit FILE=<draft> FIXTURES="$fixtures_path"`. It has
to pass before you post.
If it fails, rewrite the prose instead of trying to get past the check.
Finally:

```sh
gh issue comment <N> --body-file <draft>
```

For an issue with several targets, post one comment per target. Leave the
issue open until the last one is decided.

## 9. Adopt or drop

Once the user has confirmed the verdict, open the config PR from the serving
worktree (the [review-change](../review-change/SKILL.md) review and the
`resolve-issue` commit, push and PR conventions apply, including its
comments/docs sweep — update or delete runbook/agent prose the adopt/peer
change makes false; see
[comments-and-docs.md](../../docs/agents/comments-and-docs.md)):

- **adopt:** move `<alias>` onto the candidate's entry and drop `-next`. The
  old incumbent is deleted or kept as a named peer, whichever the user picks.
  In the same PR, update that alias's entry under `comparators` in
  `scripts/llm-radar-policy.json`: the new incumbent, and its rows (or a
  recorded absence) on each leaderboard of the alias's role, keeping the
  unscored `hf-releases` absence. The `llm-radar` flake check fails until
  they match.
- **peer:** rename `-next` to a lasting alias the user picks (for example
  `text-nemotron`).
- **reject / defer:** no PR. Preserve the worktree and branch for the user's
  decision, and report its path and state using the shared **Commit, PR,
  teardown** preservation procedure in `resolve-issue`. Let autoUpgrade revert
  the host, or redeploy `main` if the user wants it gone now. That redeploy
  needs a grant covering it; ask only if the existing one does not.

For published adopt/peer work, follow **Commit, PR, teardown** in
`resolve-issue`: verify the checked-out branch and publication, check
tracked, untracked and ignored files, and use ordinary `git worktree remove`.
Any status output beyond that procedure's explicit
generated-file allowance, failed verification or refused removal means
preserve the worktree and report its path and state without publishing private
contents or sensitive paths. Never automatically stage, commit, delete or
relocate unknown work to clean up.

Put `Closes #<N>` in the PR when this is the last target, and run
`task llm:eval:audit FILE=<pr-body-file> FIXTURES="$fixtures_path"` on the PR
body as well. After the merge and deploy, show
`task llm:models:prune HOST=<host>` (a dry run) to the user. Only run
`APPLY=true` with their go-ahead, because it deletes weights on the host.

Report back with:

- the verdict and the comment URL
- the PR URL, if one was opened
- any checks the issue asked for that were out of scope, failed or were
  deferred, with any missing prerequisites and commands or steps still needed
- whether the fixtures commit still needs pushing
