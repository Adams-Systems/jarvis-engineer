## Delegation mechanics (Claude Code)

The sub-agents are defined in `.claude/agents`.

## Review (Claude Code)

On Claude Code, do not use `jarvis-reviewer`. Review changes with the `jarvis-review-workflow` workflow (`~/.claude/workflows/jarvis-review-workflow.js`), passing `{task, base?}` (omit `base` unless the task names one). It runs the `review-routing` probe, dispatches the selected specialized reviewers (`jarvis-security-reviewer`, `jarvis-code-reviewer`, `jarvis-database-reviewer`) in parallel, and merges their findings.

- `approved` (`report` is `No actionable issues found.`): review passed.
- `findings` or `incomplete`: fix any findings (or report missing/failed reviewers) and re-run `jarvis-review-workflow` as a new run on the updated diff.
- `docs-only` or `no-changes`: no reviewer ran; state why from `reasons`.
- `failed`: report the error and stop.
