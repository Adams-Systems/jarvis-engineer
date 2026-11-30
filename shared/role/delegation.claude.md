## Delegation mechanics (Claude Code)

The sub-agents are defined in `.claude/agents`.

## Review fan-out (Claude Code)

On Claude Code, do not use `jarvis-reviewer`. Review with the specialized reviewers, selected by the `review-routing` probe, not by judgment. Run it from the repository root, adding the base only if the task names one:

```sh
bash ~/.claude/skills/review-routing/probe.sh [base]
```

It prints `BASE`, `FILE`, `ROUTE`, `REVIEWERS` and `REASON` records (and `NOTICE`, `SQL`, `CONTAINER` when they apply); the skill documents each. Run exactly the reviewers on the `REVIEWERS` line: `security` is `jarvis-security-reviewer`, `code` is `jarvis-code-reviewer`, `database` is `jarvis-database-reviewer`. `REVIEWERS none` means no reviewer; say why from `REASON`. A `CONTAINER` record is not a reviewer, a flag: tell `jarvis-security-reviewer` in its prompt, so it also applies the Docker hardening skill. `NOTICE base-head` means committed changes are not reviewed; tell the user. On `ERROR`, report it and stop.

Dispatch every selected reviewer in one message, so they run in parallel. Each prompt carries the task, `Base: <base>`, the changed files, `Reviewers in this run: <names>`, the instruction to run `git diff <base>` itself, and, in the security reviewer's prompt only, `Container surface: <paths>` when the probe printed `CONTAINER` records.

Merge the results yourself. Owners: security has authentication, authorization, injection (SQL included), SSRF, deserialization, secrets, crypto, trust-boundary validation, dependencies and manifests, container/CI/sandbox config (agent tool grants included), and database grants; database has SQL, schema/DDL, migrations, query cost, indexes, N+1, locking, transactions, dialect and PII columns; code has everything else. Same file, overlapping lines and same root cause: keep one finding, at the highest severity, in the owner's wording. Order by severity, then security, database, code. Label each finding with its reviewer. Add no summary.

Approve only when every selected reviewer returns `No actionable issues found.` After `jarvis-coder` fixes findings, re-run the probe and every reviewer it selects on the new diff.
