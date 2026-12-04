---
name: review-routing
description: Decides which reviewers a change needs (security, code, database) and prints the base to review against. Run its probe before dispatching or running any review; do not apply the docs-only, SQL or base rules by judgment.
---

# Review routing

`probe.sh` is the single source of the review routing rules: the docs-only skip, the instruction-file list, the SQL path and content triggers, and the base fallback. Run it; do not re-derive its answer.

## Run it

From inside the repository, through bash (the exec bit is not relied on):

```sh
bash ~/.claude/skills/review-routing/probe.sh [base]    # Claude Code
bash ~/.agents/skills/review-routing/probe.sh [base]    # Codex
bash ~/.gemini/config/skills/review-routing/probe.sh [base]    # Antigravity
```

Pass `base` only when the task names one (a commit, branch or tag). It must resolve to a commit and must not start with `-`.

## Output

One record per line:

```
BASE <sha | HEAD | empty-tree sha>
NOTICE base-head              no merge-base or upstream found: committed changes are not reviewed
FILE <path>                   one per changed or untracked file
CONTAINER <path>              a Docker or compose file
SQL content                   fixed text: SQL-looking content is in the diff
ROUTE review | docs-only | no-changes
REVIEWERS security code [database] | none
REASON <text>                 why each reviewer was selected or skipped
```

On failure the output is `ERROR <text>` and the exit status is 2 (not a git work tree) or 3 (bad base).

## Use it

- The change under review is `git diff <BASE>` plus every untracked file (`git ls-files --others --exclude-standard`).
- Run exactly the reviewers named by `REVIEWERS`: `security` is `jarvis-security-reviewer`, `code` is `jarvis-code-reviewer`, `database` is `jarvis-database-reviewer`.
- `REVIEWERS none` means no reviewer and no review pass. Say why from `REASON` (`docs-only` or `no-changes`).
- `NOTICE base-head` must reach the user: only uncommitted changes were reviewed.
- `CONTAINER` is a flag, not a reviewer: tell the security reviewer so it also applies the Docker hardening skill.
- Each reviewer runs `git diff <BASE>` itself; hand it the base, the `FILE` list and the names in `REVIEWERS`.
