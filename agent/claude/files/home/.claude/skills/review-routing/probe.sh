#!/usr/bin/env bash
#
# Decides which reviewers a change needs. This script is the only place that
# knows the docs-only rule, the instruction-file list, the SQL triggers and the
# base fallback chain; every consumer calls it and copies none of it.
#
# Usage: probe.sh [base]      (run inside the repository; invoke it through bash)
#
# Prints one record per line:
#   BASE <sha | HEAD | empty-tree sha>
#   NOTICE base-head            only when no merge-base or upstream was found
#   FILE <path>                 one per changed or untracked file
#   CONTAINER <path>            one per Docker or compose file (a flag, not a reviewer)
#   SQL content                 fixed text, once, when the diff holds SQL-looking content
#                               (never the matched source: output is copied by a model)
#   ROUTE review | docs-only | no-changes
#   REVIEWERS security code [database] | none
#   REASON <text>               why each reviewer was selected or skipped
# On failure prints `ERROR <text>` and exits 2 (not a git work tree) or 3 (bad
# base argument).
#
# Portable to bash 3.2 and BSD tools: no mapfile, no associative arrays, no
# sed -i, no readlink -f.

set -u

# Docs-shaped paths. Instruction files (agent, skill, rule and role prompts for
# Claude, Codex and Jarvis) match too, but they grant tools and models, so they
# are reviewed.
DOCS_PATH='^docs/|\.md$'
INSTRUCTION_PATH='(^|/)(\.claude|\.codex|\.agents|\.gemini|\.jarvis|shared|agents|skills)/|(^|/)(CLAUDE|AGENTS|GEMINI|ROLE|SKILL)\.md$'
SQL_PATH='\.sql$|(^|/)(migrations?|schema|db|database|sql|queries)(/|$)'
SQL_CONTENT='(select .* from|insert into|update .* set|delete from|create (table|index)|alter table|drop (table|index)|database/sql|sqlx|gorm|pgx|sqlc|QueryContext|ExecContext|BeginTx|\.(Query|QueryRow|Exec|Prepare)(Context)?\(|^[+-][[:space:]]*(select|update|insert|where|join)[[:space:]])'
CONTAINER_PATH='(^|/)(Dockerfile[^/]*|[^/]+\.dockerfile|\.dockerignore|(docker-)?compose[^/]*\.ya?ml)$|(^|/)agent/[^/]+/[^/]+\.ya?ml$'

fail() {
	printf 'ERROR %s\n' "$2"
	exit "$1"
}

# has_sql_content <base> -- succeeds when SQL-looking text was added or removed
# outside markdown, untracked files included. It reports a yes or no only: the
# matched text is source under review and must not reach the output.
has_sql_content() {
	{
		git diff --no-renames -U0 "$1" -- . ':!*.md' | grep -E '^[+-]' | grep -Ev '^(\+\+\+|---) '
		git ls-files -z --others --exclude-standard -- . ':!*.md' |
			while IFS= read -r -d '' path; do sed 's/^/+/' "$path" 2>/dev/null; done
	} | grep -Eiqa "$SQL_CONTENT"
}

[ "$#" -le 1 ] || fail 3 'usage: probe.sh [base]'

root=$(git rev-parse --show-toplevel 2>/dev/null) || fail 2 'not a git work tree'
cd "$root" || fail 2 'cannot enter the repository root'

head_fallback=
if [ "$#" -eq 1 ]; then
	case "$1" in
	-*) fail 3 'base must not start with a dash' ;;
	esac
	base=$(git rev-parse --verify -q "$1^{commit}" 2>/dev/null) || fail 3 'base does not resolve to a commit'
else
	base=$(git merge-base HEAD origin/HEAD 2>/dev/null || git merge-base HEAD origin/main 2>/dev/null || git merge-base HEAD origin/master 2>/dev/null || git merge-base HEAD '@{upstream}' 2>/dev/null) || {
		base=HEAD
		head_fallback=1
	}
	if ! git rev-parse --verify -q HEAD >/dev/null; then
		base=$(git hash-object -t tree /dev/null)
		head_fallback=
	fi
fi

# --no-renames lists a rename as a removal plus an addition, so moving an
# instruction or source file under docs/ still lists the path it left.
files=$({ git -c core.quotepath=off diff --no-renames --name-only "$base" --; git -c core.quotepath=off ls-files --others --exclude-standard; } | LC_ALL=C sort -u)

printf 'BASE %s\n' "$base"
[ -z "$head_fallback" ] || echo 'NOTICE base-head'

if [ -z "$files" ]; then
	echo 'ROUTE no-changes'
	echo 'REVIEWERS none'
	echo 'REASON no reviewer: no changes'
	exit 0
fi

printf '%s\n' "$files" | sed 's/^/FILE /'
printf '%s\n' "$files" | grep -v '\.md$' | grep -E "$CONTAINER_PATH" | sed 's/^/CONTAINER /'

sql_content=
if has_sql_content "$base"; then
	sql_content=1
	echo 'SQL content'
fi

non_docs=$(printf '%s\n' "$files" | grep -Ev "$DOCS_PATH")
instructions=$(printf '%s\n' "$files" | grep -E "$INSTRUCTION_PATH")
if [ -z "$non_docs" ] && [ -z "$instructions" ]; then
	echo 'ROUTE docs-only'
	echo 'REVIEWERS none'
	echo 'REASON no reviewer: docs-only change (every changed path is docs and none is an instruction file)'
	exit 0
fi

sql_paths=$(printf '%s\n' "$files" | grep -E "$SQL_PATH" | tr '\n' ',' | sed 's/,$//; s/,/, /g')

echo 'ROUTE review'
if [ -n "$sql_paths" ] || [ -n "$sql_content" ]; then
	echo 'REVIEWERS security code database'
else
	echo 'REVIEWERS security code'
fi
echo 'REASON security: change is not docs-only'
echo 'REASON code: change is not docs-only'
if [ -n "$sql_paths" ]; then
	printf 'REASON database: SQL path: %s\n' "$sql_paths"
elif [ -n "$sql_content" ]; then
	echo 'REASON database: SQL content match'
else
	echo 'REASON database: skipped, no SQL path or content match'
fi
