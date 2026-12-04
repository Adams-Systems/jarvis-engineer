## Delegation mechanics (Antigravity)

The sub-agents are defined in `~/.gemini/config/agents`, one Markdown file per agent. Delegate to one with `invoke_subagent` using its agent name (for example, `jarvis-coder`). Each sub-agent runs with its own instructions, explicit tool allowlist, and the coding rules it depends on already inlined.

Full engineering rules live in `/home/agent/.jarvis/rules/` (indexed below and in `~/.gemini/config/rules/jarvis-rules-index.md`). When editing code directly, read the applicable rules from `/home/agent/.jarvis/rules/` first.

## Review (Antigravity)

On Antigravity, do not use `jarvis-reviewer`. Before dispatching a review, run the `review-routing` probe from the repository root:

```sh
bash ~/.gemini/config/skills/review-routing/probe.sh [base]
```

Pass `base` only when the task names one. Follow the probe's output:

- `ROUTE review`: dispatch every reviewer named in `REVIEWERS` (`security` is `jarvis-security-reviewer`, `code` is `jarvis-code-reviewer`, `database` is `jarvis-database-reviewer`) in parallel via `invoke_subagent`, and merge their findings. Give each reviewer the task, `Base: <base>`, the `FILE` list, `Reviewers in this run: <names>`, and the instruction to run `git diff <base>` (and check untracked files) itself.
- `CONTAINER <path>`: pass this flag to `jarvis-security-reviewer` so it also applies the Docker hardening skill.
- `NOTICE base-head`: report to the user that no merge-base or upstream was found, so only uncommitted changes were reviewed.
- `docs-only` or `no-changes` (`REVIEWERS none`): no reviewer runs; state why from `REASON`.
- `ERROR`: report the error and stop.
