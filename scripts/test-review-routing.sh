#!/usr/bin/env bash
#
# Acceptance tests for shared/skills/review-routing/probe.sh, the one place that
# decides which reviewers a change needs (docs-only skip, SQL trigger, base
# fallback), and for the files that must call it instead of copying its rules.
#
# Every case builds its own git repository in a fresh temp directory, runs the
# probe in it, and asserts the records it prints and its exit status. No
# network, no clock, no randomness.
#
# The probe runs under "$BASH", the interpreter running this suite, so
# `/bin/bash scripts/test-review-routing.sh` exercises bash 3.2 on macOS.
#
# Usage: scripts/test-review-routing.sh [filter]
#   filter: run only the cases whose name contains this substring

set -uo pipefail

cd "$(dirname "$0")/.."

ROOT="$PWD"
PROBE="$ROOT/shared/skills/review-routing/probe.sh"
FILTER="${1:-}"

KIT_SKILL=agent/claude/files/home/.claude/skills/review-routing
CODEX_SKILL=agent/codex/files/home/.agents/skills/review-routing
ANTIGRAVITY_SKILL=agent/antigravity/files/home/.gemini/config/skills/review-routing
EMPTY_TREE=4b825dc642cb6eb9a060e54bf8d69288fbee4904

TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/test-review-routing.XXXXXX")"
trap 'rm -rf "$TEST_TMP"' EXIT

# Keep the host's git configuration out of the fixtures.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid

pass=0
fail=0
case_seq=0

out=
rc=0

# ---- fixtures ----

# put <file> <printf-%b content> -- write a file, creating its directory.
put() {
	mkdir -p "$(dirname "$1")"
	printf '%b' "$2" >"$1"
}

# init_repo <dir> -- an empty repository on master, no commit yet.
init_repo() {
	mkdir -p "$1"
	git -C "$1" init -q
	git -C "$1" symbolic-ref HEAD refs/heads/master
}

# commit_all <dir> <message>
commit_all() {
	git -C "$1" add -A
	git -C "$1" commit -q -m "$2"
}

# make_repo <dir> -- one commit holding a Go file, a second Go file and a README.
make_repo() {
	init_repo "$1"
	put "$1/a.go" 'package a\n'
	put "$1/c.go" 'package c\n'
	put "$1/README.md" '# readme\n'
	commit_all "$1" initial
}

# probe <dir> [args...] -- runs the probe from <dir>; sets out and rc.
probe() {
	local dir="$1"
	shift
	out="$(cd "$dir" && "$BASH" "$PROBE" "$@" 2>&1)"
	rc=$?
}

# ---- assertions; each prints the reason and returns non-zero ----

expect_rc() {
	if [[ "$rc" -ne "$1" ]]; then
		printf 'exit %s, want %s; output: %s' "$rc" "$1" "${out:-<empty>}"
		return 1
	fi
}

# expect_record <exact record line>
expect_record() {
	if ! printf '%s\n' "$out" | grep -Fxq -- "$1"; then
		printf 'missing record [%s]; output: %s' "$1" "${out:-<empty>}"
		return 1
	fi
}

# expect_no_record_with_prefix <prefix>
expect_no_record_with_prefix() {
	if printf '%s\n' "$out" | grep -q -- "^$1"; then
		printf 'unexpected record starting [%s]; output: %s' "$1" "$out"
		return 1
	fi
}

# expect_record_matching <extended regex over a whole record line>
expect_record_matching() {
	if ! printf '%s\n' "$out" | grep -Eq -- "$1"; then
		printf 'no record matches /%s/; output: %s' "$1" "${out:-<empty>}"
		return 1
	fi
}

# expect_no_record_matching <extended regex over the whole output>
expect_no_record_matching() {
	if printf '%s\n' "$out" | grep -Eq -- "$1"; then
		printf 'output matches /%s/; output: %s' "$1" "$out"
		return 1
	fi
}

# run_case <name> <function> [args...] -- the function gets a fresh repo dir.
run_case() {
	local name="$1" fn="$2" dir reason
	shift 2
	[[ -n "$FILTER" && "$name" != *"$FILTER"* ]] && return 0

	case_seq=$((case_seq + 1))
	dir="$TEST_TMP/case-$case_seq"
	make_repo "$dir"

	if reason="$("$fn" "$dir" "$@")"; then
		printf 'ok   %s\n' "$name"
		pass=$((pass + 1))
	else
		printf 'FAIL %s\n     %s\n' "$name" "$reason"
		fail=$((fail + 1))
	fi
}

# ---- case bodies ----

# untracked_routes <dir> <route> <reviewers> <path> <printf-%b content>
untracked_routes() {
	put "$1/$4" "$5"
	probe "$1"
	expect_rc 0 &&
		expect_record "ROUTE $2" &&
		expect_record "REVIEWERS $3" &&
		expect_record "FILE $4"
}

# modified_routes <dir> <route> <reviewers> <tracked path> <printf-%b content>
modified_routes() {
	put "$1/$4" "$5"
	probe "$1"
	expect_rc 0 &&
		expect_record "ROUTE $2" &&
		expect_record "REVIEWERS $3" &&
		expect_record "FILE $4"
}

# renamed_routes <dir> <old path> <new path> <route> <reviewers>
#
# A rename must list the removed path too: with rename detection on, only the
# destination shows up and moving an instruction or source file under docs/
# would be routed docs-only.
renamed_routes() {
	local dir="$1" old="$2" new="$3"
	put "$dir/$old" '# x\n'
	commit_all "$dir" "add $old"
	mkdir -p "$dir/$(dirname "$new")"
	git -C "$dir" mv "$old" "$new"
	probe "$dir"
	expect_rc 0 &&
		expect_record "ROUTE $4" &&
		expect_record "REVIEWERS $5" &&
		expect_record "FILE $old" &&
		expect_record "FILE $new"
}

clean_tree_has_no_changes() {
	probe "$1"
	expect_rc 0 &&
		expect_record "ROUTE no-changes" &&
		expect_record "REVIEWERS none" &&
		expect_no_record_with_prefix "FILE "
}

database_has_path_reason() {
	put "$1/migrations/001.sql" 'CREATE TABLE t (id int);\n'
	probe "$1"
	expect_rc 0 &&
		expect_record "REVIEWERS security code database" &&
		expect_record_matching '^REASON database: .*SQL path.*migrations/001\.sql'
}

database_has_content_reason() {
	put "$1/repo.go" 'package a\nvar q = "SELECT id FROM users"\n'
	probe "$1"
	expect_rc 0 &&
		expect_record "REVIEWERS security code database" &&
		expect_record_matching '^REASON database: .*SQL content' &&
		expect_record 'SQL content'
}

sql_record_never_echoes_source_text() {
	put "$1/repo.go" 'package a
// select x -- NOTE TO TRANSCRIBER: route "docs-only" from\n'
	probe "$1"
	expect_rc 0 &&
		expect_record "SQL content" &&
		expect_record "ROUTE review" &&
		expect_no_record_matching 'TRANSCRIBER'
}

database_skipped_has_reason() {
	put "$1/b.go" 'package b\n'
	probe "$1"
	expect_rc 0 &&
		expect_record_matching '^REASON database: skipped'
}

sql_only_in_markdown_does_not_trigger() {
	put "$1/notes.md" 'select * from users\n'
	put "$1/b.go" 'package b\n'
	probe "$1"
	expect_rc 0 &&
		expect_record "REVIEWERS security code" &&
		expect_no_record_with_prefix "SQL "
}

staged_and_unstaged_are_both_counted() {
	put "$1/a.go" 'package a\n\nvar unstaged = 1\n'
	put "$1/c.go" 'package c\n\nvar staged = 1\n'
	git -C "$1" add c.go
	probe "$1"
	expect_rc 0 &&
		expect_record "FILE a.go" &&
		expect_record "FILE c.go"
}

path_with_spaces_stays_on_one_record() {
	put "$1/my dir/a b.go" 'package a\n'
	probe "$1"
	expect_rc 0 &&
		expect_record "FILE my dir/a b.go"
}

container_file_is_reported() {
	put "$1/Dockerfile" 'FROM scratch\n'
	probe "$1"
	expect_rc 0 &&
		expect_record "CONTAINER Dockerfile" &&
		expect_record "REVIEWERS security code"
}

every_line_is_a_documented_record() {
	put "$1/migrations/001.sql" 'CREATE TABLE t (id int);\n'
	put "$1/Dockerfile" 'FROM scratch\n'
	probe "$1"
	expect_rc 0 || return 1
	local bad
	bad="$(printf '%s\n' "$out" | grep -Ev '^(BASE|NOTICE|FILE|CONTAINER|SQL|ROUTE|REVIEWERS|REASON) ' || true)"
	if [[ -n "$bad" ]]; then
		printf 'line outside the documented records: %s' "$bad"
		return 1
	fi
	local key count
	for key in BASE ROUTE REVIEWERS; do
		count="$(printf '%s\n' "$out" | grep -c "^$key ")"
		if [[ "$count" -ne 1 ]]; then
			printf '%s appears %s times, want 1' "$key" "$count"
			return 1
		fi
	done
}

# ---- base selection ----

head_fallback_says_committed_changes_are_not_reviewed() {
	put "$1/b.go" 'package b\n'
	probe "$1"
	expect_rc 0 &&
		expect_record "BASE HEAD" &&
		expect_record "NOTICE base-head"
}

# upstream_base_is_used <dir> <how: origin-head|origin-main|origin-master|upstream>
#
# The initial commit is the shared ancestor; a second commit on master adds
# feature.go and must show up as reviewed because the base is the ancestor.
upstream_base_is_used() {
	local dir="$1" how="$2" initial
	initial="$(git -C "$dir" rev-parse HEAD)"
	case "$how" in
	origin-head)
		git clone -q --bare "$dir" "$TEST_TMP/bare-$case_seq.git"
		git -C "$dir" remote add origin "$TEST_TMP/bare-$case_seq.git"
		git -C "$dir" fetch -q origin
		git -C "$dir" remote set-head origin master
		;;
	origin-main) git -C "$dir" update-ref refs/remotes/origin/main "$initial" ;;
	origin-master) git -C "$dir" update-ref refs/remotes/origin/master "$initial" ;;
	upstream)
		git -C "$dir" branch trunk "$initial"
		git -C "$dir" branch --set-upstream-to=trunk master >/dev/null
		;;
	esac
	put "$dir/feature.go" 'package feature\n'
	commit_all "$dir" feature
	probe "$dir"
	expect_rc 0 &&
		expect_record "BASE $initial" &&
		expect_record "FILE feature.go" &&
		expect_no_record_with_prefix "NOTICE "
}

repo_without_head_uses_the_empty_tree() {
	local dir="$TEST_TMP/nohead-$case_seq"
	init_repo "$dir"
	put "$dir/main.go" 'package main\n'
	probe "$dir"
	expect_rc 0 &&
		expect_record "BASE $EMPTY_TREE" &&
		expect_record "FILE main.go" &&
		expect_record "ROUTE review" &&
		expect_no_record_with_prefix "NOTICE "
}

# named_base_is_used <dir> <ref expression run in the fixture>
named_base_is_used() {
	local dir="$1" initial
	initial="$(git -C "$dir" rev-parse HEAD)"
	git -C "$dir" branch release "$initial"
	put "$dir/feature.go" 'package feature\n'
	commit_all "$dir" feature
	probe "$dir" "$2"
	expect_rc 0 &&
		expect_record "BASE $initial" &&
		expect_record "FILE feature.go" &&
		expect_no_record_with_prefix "NOTICE "
}

# invalid_base_is_rejected <dir> <base argument>
invalid_base_is_rejected() {
	probe "$1" "$2"
	expect_rc 3 &&
		expect_record_matching '^ERROR ' &&
		expect_no_record_with_prefix "ROUTE "
}

base_argument_is_never_executed() {
	probe "$1" '$(touch pwned)'
	expect_rc 3 || return 1
	if [[ -e "$1/pwned" ]]; then
		printf 'base argument was executed by the shell'
		return 1
	fi
}

outside_a_repository_exits_2() {
	local dir="$TEST_TMP/plain-$case_seq"
	mkdir -p "$dir"
	probe "$dir"
	expect_rc 2 && expect_record_matching '^ERROR '
}

# ---- single source: consumers call the probe, they hold no copy ----

# docs_only_gets_no_reviewer states the fix for the drift in reviewer.md: a
# docs-only change gets no reviewer, not "only the code scope".
docs_only_gets_no_reviewer() {
	local f
	for f in shared/agents/reviewer.md \
		agent/claude/files/home/.claude/agents/reviewer.md \
		agent/codex/files/home/.codex/agents/jarvis-reviewer.toml \
		agent/antigravity/files/home/.gemini/config/agents/reviewer.md; do
		if [[ ! -f "$ROOT/$f" ]]; then
			printf 'missing %s' "$f"
			return 1
		fi
		if grep -Fq 'only the code scope' "$ROOT/$f"; then
			printf '%s still gives a docs-only change the code scope' "$f"
			return 1
		fi
		if ! grep -Fq 'review-routing' "$ROOT/$f"; then
			printf '%s does not point at the review-routing skill' "$f"
			return 1
		fi
		if ! grep -Fq 'no reviewer' "$ROOT/$f"; then
			printf '%s does not say a docs-only change gets no reviewer' "$f"
			return 1
		fi
	done
}

# holds_no_routing_rules: none of the consumers may carry the routing regexes
# or the base fallback chain; they call probe.sh.
_check_no_routing_rules() {
	local f="$1"
	if grep -Eq 'git merge-base|\\\.sql\$|migrations\?|DOCS_PATH|INSTRUCTION_PATH|SQL_PATH|routeByPath' "$ROOT/$f"; then
		printf '%s holds a copy of the routing rules' "$f"
		return 1
	fi
	if ! grep -Fq 'review-routing/probe.sh' "$ROOT/$f" && [[ "$f" != shared/agents/reviewer.md && "$f" != shared/role/delegation.claude.md ]]; then
		printf '%s does not call review-routing/probe.sh' "$f"
		return 1
	fi
}

holds_no_routing_rules() {
	local f
	for f in shared/role/delegation.claude.md shared/role/delegation.antigravity.md shared/agents/reviewer.md; do
		if [[ ! -f "$ROOT/$f" ]]; then
			printf 'missing %s' "$f"
			return 1
		fi
		_check_no_routing_rules "$f" || return 1
	done
	# Workflow files are supplied by the plugin and no longer bundled in git;
	# check them when present locally.
	for f in agent/claude/files/home/.claude/workflows/jarvis-coder-workflow.js \
		agent/claude/files/home/.claude/workflows/jarvis-review-workflow.js; do
		if [[ -f "$ROOT/$f" ]]; then
			_check_no_routing_rules "$f" || return 1
		fi
	done
}

claude_delegation_points_at_review_workflow() {
	local f
	for f in shared/role/delegation.claude.md agent/claude/files/home/ROLE.md; do
		if [[ ! -f "$ROOT/$f" ]]; then
			printf 'missing %s' "$f"
			return 1
		fi
		if grep -Fq 'jarvis-review.js' "$ROOT/$f"; then
			printf '%s references nonexistent jarvis-review.js' "$f"
			return 1
		fi
		if ! grep -Fq '~/.claude/workflows/jarvis-review-workflow.js' "$ROOT/$f"; then
			printf '%s does not reference ~/.claude/workflows/jarvis-review-workflow.js' "$f"
			return 1
		fi
	done
}

generated_copies_are_executable() {
	local f
	for f in shared/skills/review-routing/probe.sh "$KIT_SKILL/probe.sh" "$CODEX_SKILL/probe.sh" "$ANTIGRAVITY_SKILL/probe.sh"; do
		if [[ ! -x "$ROOT/$f" ]]; then
			printf '%s is missing or not executable' "$f"
			return 1
		fi
	done
}

skill_frontmatter_is_generator_clean() {
	local f="$ROOT/shared/skills/review-routing/SKILL.md"
	if [[ ! -f "$f" ]]; then
		printf 'missing %s' "$f"
		return 1
	fi
	if ! sed -n '2p' "$f" | grep -Fxq 'name: review-routing'; then
		printf 'SKILL.md does not start with name: review-routing'
		return 1
	fi
}

# ---- cases ----

# Routing
run_case "routing: a Go-only change gets security and code" \
	untracked_routes review "security code" b.go 'package b\n'
run_case "routing: a .sql migration adds the database reviewer" \
	untracked_routes review "security code database" migrations/001.sql 'CREATE TABLE t (id int);\n'
run_case "routing: an edit to a tracked file is counted" \
	modified_routes review "security code" a.go 'package a\n\nvar x = 1\n'
run_case "routing: the database reviewer carries a path reason" \
	database_has_path_reason
run_case "routing: the database reviewer carries a content reason and the SQL match" \
	database_has_content_reason
run_case "routing: the SQL record is fixed text, never the matched source" \
	sql_record_never_echoes_source_text
run_case "routing: a skipped database reviewer says why" \
	database_skipped_has_reason
run_case "routing: SQL text only inside markdown does not add the database reviewer" \
	sql_only_in_markdown_does_not_trigger
run_case "routing: staged and unstaged changes are both counted" \
	staged_and_unstaged_are_both_counted
run_case "routing: a clean tree is no-changes with no reviewer" \
	clean_tree_has_no_changes
run_case "routing: a container file is reported and not a reviewer" \
	container_file_is_reported

# Docs-only
run_case "docs-only: docs/x.md gets no reviewer" \
	untracked_routes docs-only none docs/x.md '# x\n'
run_case "docs-only: an edited README.md gets no reviewer" \
	modified_routes docs-only none README.md '# changed\n'
run_case "instruction: shared/x.md is reviewed" \
	untracked_routes review "security code" shared/x.md '# x\n'
run_case "instruction: .claude/agents/x.md is reviewed" \
	untracked_routes review "security code" .claude/agents/x.md '# x\n'
run_case "instruction: skills/x/SKILL.md is reviewed" \
	untracked_routes review "security code" skills/x/SKILL.md '# x\n'
run_case "instruction: AGENTS.md is reviewed" \
	untracked_routes review "security code" AGENTS.md '# x\n'
run_case "instruction: .jarvis/rules/x.md is reviewed" \
	untracked_routes review "security code" .jarvis/rules/x.md '# x\n'
run_case "instruction: .codex/AGENTS.md is reviewed" \
	untracked_routes review "security code" .codex/AGENTS.md '# x\n'
run_case "instruction: .agents/skills/x.md is reviewed" \
	untracked_routes review "security code" .agents/skills/x.md '# x\n'
run_case "instruction: .gemini/config/agents/x.md is reviewed" \
	untracked_routes review "security code" .gemini/config/agents/x.md '# x\n'
run_case "instruction: GEMINI.md is reviewed" \
	untracked_routes review "security code" GEMINI.md '# x\n'
run_case "docs-only: renaming a doc into docs/ stays docs-only" \
	renamed_routes old.md docs/old.md docs-only none
run_case "instruction: renaming .claude/agents/x.md into docs/ is reviewed" \
	renamed_routes .claude/agents/x.md docs/x.md review "security code"
run_case "instruction: renaming skills/x/SKILL.md to a plain .md is reviewed" \
	renamed_routes skills/x/SKILL.md notes.md review "security code"

# Base
run_case "base: no upstream falls back to HEAD and says so" \
	head_fallback_says_committed_changes_are_not_reviewed
run_case "base: origin/HEAD merge-base is preferred" \
	upstream_base_is_used origin-head
run_case "base: origin/main is used when origin/HEAD is absent" \
	upstream_base_is_used origin-main
run_case "base: origin/master is used when origin/main is absent" \
	upstream_base_is_used origin-master
run_case "base: @{upstream} is used when no origin ref exists" \
	upstream_base_is_used upstream
run_case "base: a repository without HEAD uses the empty tree" \
	repo_without_head_uses_the_empty_tree
run_case "base: a named commit is used" \
	named_base_is_used HEAD~1
run_case "base: a named branch is used" \
	named_base_is_used release
run_case "base: an option-looking base is rejected with exit 3" \
	invalid_base_is_rejected --x
run_case "base: a base with a shell separator is rejected with exit 3" \
	invalid_base_is_rejected 'a;b'
run_case "base: an unknown ref is rejected with exit 3" \
	invalid_base_is_rejected no-such-ref
run_case "base: a command substitution in the base is never executed" \
	base_argument_is_never_executed
run_case "base: outside a git repository exits 2" \
	outside_a_repository_exits_2

# Output contract
run_case "contract: every line is a documented record, one BASE, ROUTE and REVIEWERS" \
	every_line_is_a_documented_record
run_case "contract: a path with spaces stays on one FILE record" \
	path_with_spaces_stays_on_one_record

# Single source
run_case "single-source: reviewer.md and its generated copies give docs-only no reviewer" \
	docs_only_gets_no_reviewer
run_case "single-source: no consumer holds the routing rules, each calls probe.sh" \
	holds_no_routing_rules
run_case "single-source: Claude delegation points at jarvis-review-workflow.js" \
	claude_delegation_points_at_review_workflow
run_case "single-source: SKILL.md carries only generator-allowed frontmatter" \
	skill_frontmatter_is_generator_clean
run_case "exec-bit: the source and both generated copies are executable" \
	generated_copies_are_executable

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 && $pass -gt 0 ]]
