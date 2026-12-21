# Review packet template

Use for every `review` dispatch so cycles converge, alongside the inputs
required by **Review and validate** in `SKILL.md`. The reviewer follows
[review-change](../../review-change/SKILL.md) for the checklist (scope,
architecture, comments/docs, privacy and the rest), the finding labels, the
cross-checklist rules and the report; this packet adds the factory mechanics.

Include in the packet:

- **Acceptance bar.** The bar recorded in the task's packet at dispatch
  ([packets.md](packets.md#packet-fields)), against which every finding is
  judged.
- **Finding labels.** As
  [review-change](../../review-change/SKILL.md#finding-labels) defines them.
  In a delta review, a finding of a class cycle 1 did not raise also carries
  `new-class`.
- **Delta review (cycle 2 on).** The packet gives the reviewer the prior
  cycle's findings, the diff since the last reviewed head (when `origin/main`
  was merged in between, the interdiff of the PR's own base/head diffs, not
  main's changes) and the acceptance bar. The reviewer verifies each prior
  finding as fixed or still open and reviews only the changed lines. A new
  finding outside the changed lines is non-blocking unless it is a
  `reachable-in-normal-use` correctness, security or data-loss defect.
- **Verdict format.** End the turn with the complete review-change report
  followed by the FACTORY-REPORT block (the packet's required output in
  [packets.md](packets.md#packet-fields)), with `role: review`, `head:` the
  head SHA this packet names as the revision under review (never `none`; for
  uncommitted edits, the snapshot commit from [Reviewing uncommitted
  edits](../../review-change/SKILL.md#reviewing-uncommitted-edits)) and
  `verdict:` `APPROVE` or `REQUEST_CHANGES`; a progress note is not a report.
- **Organization-only changes.** When the packet claims an organization-only
  change (rule 8), the supervisor's `task compare:configs` result is the
  reviewer's evidence for unchanged toplevels.

Implementer sink lists are in [packets.md](packets.md#packet-fields); the
correction-cycle cap with its document-and-hand-off default is in `SKILL.md`
(**Decisions, manual work and failures**).
