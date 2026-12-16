# Open questions

Spec problems and design gaps found during planning, implementation, or review. Blocking entries are triaged automatically by the Spec Arbiter and resolved inline (or in batch with `scripts/run-plan.sh answer`); apply accumulated `wording` entries with `scripts/run-plan.sh answer` before merge. Remove each entry once `docs/spec/` is updated.

Format:

```md
## Q<task or next number> — <short title>
- **Severity:** blocking | wording
- **Source:** <role / task ID>
- **Spec:** <file> (<rule ID>)
- **Problem:** <what is ambiguous, contradictory, or misworded>
- **Proposed wording:** <exact replacement text for the spec>
```

- **`blocking`**: behavior is unclear, unspecified, or contradictory — stop the affected part and wait for a design decision.
- **`wording`**: intent and behavior are unambiguous (typo, stale phrasing, mechanical naming alignment) — implement the clear intent, log the exact proposed wording here, and keep going without stopping.
