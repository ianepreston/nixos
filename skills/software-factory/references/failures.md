# Model and sign-in failures

The [software-factory hub](../SKILL.md#decisions-manual-work-and-failures)
points here for harness-level dispatch failures.

## Reviewer model failure

**Reviewer model failure.** A reviewer dispatch that fails with a budget
(`403 BUDGET_EXCEEDED`) or permission error on its model is a task failure:
not a correction cycle, not a review verdict, and not a boot failure, so the
harness stays on the roster. Record that model as unavailable for the run
(in `plan` metadata) even if `sys_advise_models` still recommends it, and
redispatch the same review packet on the last model known to work. Never
treat the failed dispatch as "no findings". If no model works, record review
as pending for the human. An authentication failure is not this case; it is
**Sign-in or connectivity loss**.

## Sign-in or connectivity loss

**Sign-in or connectivity loss.** A harness that loses its sign-in or its
route to the model gateway fails every model behind it. Signals: a harness
authentication failure, a 401 or 403 whose message concerns authentication
rather than budget or a model permission, or a refused or timed-out gateway
connection on two consecutive dispatches to that harness (the Omnigent
adapter lists how these appear). Move each affected task to `awaiting_manual`
with its previous phase, keep every claim, and dispatch nothing more to that
harness; continue only work on unaffected harnesses, within the caps. End the
turn with a status naming the exact remedy (for example "re-authenticate the
`claude_code` harness in Omnigent", "reconnect the VPN") and the resume
instruction (`Resume the software factory; <harness> is signed in again`).
This is not a model failure (record no model unavailable and do not
redispatch on another model of that harness), not a correction cycle, not a
review verdict and not a boot failure: the harness stays on the roster. After
the user reports the remedy done, re-check the harness with one bounded
dispatch or readiness check before resuming; a failed check keeps the tasks
waiting. A child that was mid-turn is reconciled by the adapter's collect and
resume procedure, its claim kept until it is confirmed stopped.
