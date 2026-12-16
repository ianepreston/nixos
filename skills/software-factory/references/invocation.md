# First invocation

Example requests for the [software-factory hub](../SKILL.md).

In a fresh Omnigent Polly session with this repository as its workspace:

> Read `skills/software-factory/SKILL.md` and use it to implement issues #A
> and #B serially. Stop at reviewed PRs; I will merge. Ask about unresolved
> tradeoffs or manual steps. I authorize deployments and non-destructive
> validation on `hpp-1` for this batch. Do not activate production hosts or
> workstations, change secrets, or run destructive tests.

Codex can use `$software-factory` with the same request. For queue discovery:

> Use the software-factory skill to inspect the open backlog and recommend
> three pilot issues, with dependencies and validation needs. Do not implement
> until I choose the batch.

To resume: `Resume the software factory from its recorded state; my answer
for issue #A is …`. To overlap later: explicitly request two active issues,
one implementing while the other validates, within the child cap.
