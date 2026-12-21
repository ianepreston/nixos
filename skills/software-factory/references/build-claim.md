# Build claim

The [software-factory hub](../SKILL.md#build-claim) points here.

This is the one definition of what the `build` claim covers. It covers these
commands, run by the supervisor or any descendant (implementer, reviewer,
validator, nested worker):

- `task check`, `task check:linux` and any `scripts/flake-checks.sh` mode;
- any `nix build` or `nix flake check`, directly or through a task
  (`task build`, `task build-all`, `task docs:options`);
- `nix eval` of a host configuration or a flake check
  (`.#nixosConfigurations.<host>…`, `.#checks.<system>.<name>…`);
- `task validate:<host>`, which builds the closure and also needs the
  `validation` claim;
- mutation-test loops: a check or test rerun against deliberately broken
  inputs. Run the iterations one after another, never in parallel; the whole
  loop is one covered command;
- `task hashes` and other network prefetch loops over many pins.

Cheap checks stay outside it: a single script's tests, `shellcheck`, `ruff`,
`nixfmt` on edited files, `python3 scripts/doc-links.py`,
`python3 scripts/skill-adapters.py` and `git diff --check`.

- **Who holds it.** Only the supervisor claims `build`
  (`claim build --issue <n>`), for one covered command or one agreed sequence
  at a time across the batch. Before starting, record the command, timeout,
  expected duration, log path and start time in the task's `evidence` so a
  resume can tell what holds the claim.
- **Descendants.** A descendant runs a covered command only while the
  supervisor holds `build` for it: either its packet's **Expensive steps**
  field grants that exact command, or it asks the supervisor and waits for
  the grant. Any other covered command, including a variant with different
  flags or attributes, needs a new grant. A nested orchestrator asks the same
  way; it never claims `build` itself.
- **Form.** Every covered command runs in the foreground under
  `timeout <seconds>`, with its output written to a log file and its real
  exit status read (`timeout 3600 task check >"$log" 2>&1; echo "exit=$?"`;
  never piped into `tail` or `head`). The runner neither backgrounds it nor
  ends its turn while it runs. On a Mac, an `x86_64-linux` check uses the
  remote-builder form in
  [validate-change](../../validate-change/SKILL.md#affected-linux-checks),
  never a parallel local build. A timeout (exit 124) is a failed run: report it
  with the log, do not rerun it unasked. In Omnigent, a supervisor command
  longer than the shell tool's timeout follows [Long supervisor
  commands](omnigent.md#long-supervisor-commands).
- **Status.** Every status to the user while a covered command runs (when it
  starts, at each update while waiting, and whenever the user asks whether it
  is stuck) names the command, the elapsed time against the expected
  duration, and the log path. Past the expected duration, say so and read the
  log's latest lines before calling it hung.
- **Release.** Release `build` only after the command has exited: the
  supervisor saw its exit status, or the child's report lists it under
  `checks` and names nothing covered under `still-running`.
- **Recovery.** A covered command still running after its runner's turn
  ended (an interrupted or noncompliant run) is recovery, never a permitted
  way to run one: the child reports it under `still-running`, the supervisor
  keeps `build` and the worker claim, and follows [Collecting the
  report](packets.md#collecting-the-report) until it has exited.
