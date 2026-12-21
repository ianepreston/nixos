---
name: validate-change
description: Validate a change in ianepreston/nixos on the dev host — decide which checks a diff needs (local, affected x86_64-linux flake checks, live), preflight host access, run task validate:<host> (check, probes and, where authorized, a switch), exercise the change and record evidence. Use when asked to validate, test-deploy or exercise a branch or PR on hpp-1 ("validate this branch on hpp-1", "deploy PR 1490 to dev and check it"), or when another workflow (resolve-issue, a factory validator) calls for its live validation; never for production rollout or activating amos1 or a workstation.
---

@../../../skills/validate-change/SKILL.md
