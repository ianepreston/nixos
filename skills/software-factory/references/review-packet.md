# Review packet template

Use for every `review` dispatch so cycles converge, alongside the inputs
required by **Review and validate** in `SKILL.md`.

Include in the packet:

- **Acceptance bar.** The bar recorded in the task's packet at dispatch
  (**Triage and dispatch** in `SKILL.md`), against which every finding is
  judged.
- **Finding labels.** Every finding carries `reachable-in-normal-use` (a
  normal operator or user action, input or configuration triggers it) or
  `theoretical` (it needs a contrived sequence, environment or capability).
  Only `reachable-in-normal-use` findings can block; `theoretical` ones are
  non-blocking notes. In a delta review, a finding of a class cycle 1 did not
  raise also carries `new-class`.
- **Delta review (cycle 2 on).** The packet gives the reviewer the prior
  cycle's findings, the diff since the last reviewed head (when `origin/main`
  was merged in between, the interdiff of the PR's own base/head diffs, not
  main's changes) and the acceptance bar. The reviewer verifies each prior
  finding as fixed or still open and reviews only the changed lines. A new
  finding outside the changed lines is non-blocking unless it is a
  `reachable-in-normal-use` correctness, security or data-loss defect.
- **Verdict format.** Report blocking issues only, plus short non-blocking
  notes. End the turn with the complete report followed by the FACTORY-REPORT
  block (the packet's required output in `SKILL.md`), with `role: review`,
  `head:` the head SHA this packet names as the revision under review (never
  `none`; for uncommitted edits, the snapshot commit from **Review and
  validate**, step 1, in `SKILL.md`) and `verdict:` `APPROVE` or
  `REQUEST_CHANGES`; a progress note is not a report.
- **All findings of a class in one pass.** When a defect is one instance of a
  class (for example, every sink that copies a value into evidence or a log),
  enumerate the whole class now rather than the first instance found.
- **Plausibility ceiling.** For security-sensitive scripts (credentials,
  evidence, redaction, anything parsing untrusted input), flag failure modes
  plausible at the documented trust boundary, including attacker-controlled
  input the tool is meant to process; skip contrived constructions that
  require a capability the boundary already grants.
- **Scope.** Judge the diff against the acceptance contract; do not widen it.
- **Comments and docs.** Flag stale or history-narrating comments/docs left
  by the change (finished migrations, "previously/used to/was replaced by",
  restated code). Present-tense why-nots, safety constraints, and valid
  current lifecycle phrasing stay. See
  [comments-and-docs.md](../../../docs/agents/comments-and-docs.md).

Implementer sink lists and the correction-cycle cap with its
document-and-hand-off default are in `SKILL.md` (**Decisions, manual work and
failures**).
