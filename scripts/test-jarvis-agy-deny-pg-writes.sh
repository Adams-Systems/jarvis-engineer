#!/usr/bin/env bash
#
# Acceptance tests for scripts/jarvis-agy-deny-pg-writes.sh, the Antigravity
# PreToolUse hook that hard-denies Postgres MCP write tools.
#
# Usage: scripts/test-jarvis-agy-deny-pg-writes.sh

set -uo pipefail

cd "$(dirname "$0")/.."

HOOK="./scripts/jarvis-agy-deny-pg-writes.sh"

pass=0
fail=0

# run_case <name> <stdin-payload> <expected-decision> <expected-keys-json> [expected-reason-substring]
run_case() {
	local name="$1" payload="$2" want_decision="$3" want_keys="$4" want_reason="${5:-}"
	local out rc keys decision reason

	out="$(printf '%s' "$payload" | "$HOOK" 2>&1)"
	rc=$?

	if [[ "$rc" -ne 0 ]]; then
		printf 'FAIL %s\n     want exit 0, got exit %d\n     output: %s\n' "$name" "$rc" "${out:-<empty>}"
		fail=$((fail + 1))
		return
	fi

	keys="$(printf '%s' "$out" | jq -c 'keys | sort' 2>/dev/null)"
	if [[ "$keys" != "$want_keys" ]]; then
		printf 'FAIL %s\n     want keys: %s\n     got keys:  %s\n     output:    %s\n' \
			"$name" "$want_keys" "${keys:-<invalid-json>}" "${out:-<empty>}"
		fail=$((fail + 1))
		return
	fi

	decision="$(printf '%s' "$out" | jq -r '.decision' 2>/dev/null)"
	if [[ "$decision" != "$want_decision" ]]; then
		printf 'FAIL %s\n     want decision: %s\n     got decision:  %s\n     output:        %s\n' \
			"$name" "$want_decision" "${decision:-<empty>}" "${out:-<empty>}"
		fail=$((fail + 1))
		return
	fi

	if [[ -n "$want_reason" ]]; then
		reason="$(printf '%s' "$out" | jq -r '.reason' 2>/dev/null)"
		if [[ "$reason" != *"$want_reason"* ]]; then
			printf 'FAIL %s\n     want reason substring: %s\n     got reason:            %s\n' \
				"$name" "$want_reason" "${reason:-<empty>}"
			fail=$((fail + 1))
			return
		fi
	fi

	printf 'ok   %s\n' "$name"
	pass=$((pass + 1))
}

printf '== jarvis-agy-deny-pg-writes ==\n'

# Table-driven test cases: name | payload | decision | sorted keys | reason substring
while IFS='|' read -r tc_name tc_payload tc_decision tc_keys tc_reason; do
	[[ -z "$tc_name" || "$tc_name" == \#* ]] && continue
	run_case "$tc_name" "$tc_payload" "$tc_decision" "$tc_keys" "$tc_reason"
done <<'EOF'
bare postgres_mcp_modify|{"toolCall":{"name":"postgres_mcp_modify","args":{}}}|deny|["decision","reason"]|postgres_mcp_modify
bare postgres_mcp_bulk_load_csv|{"toolCall":{"name":"postgres_mcp_bulk_load_csv","args":{}}}|deny|["decision","reason"]|postgres_mcp_bulk_load_csv
bare postgres_mcp_add_connection|{"toolCall":{"name":"postgres_mcp_add_connection","args":{}}}|deny|["decision","reason"]|postgres_mcp_add_connection
parenthesized mcp(postgres/postgres_mcp_modify)|{"toolCall":{"name":"mcp(postgres/postgres_mcp_modify)","args":{}}}|deny|["decision","reason"]|mcp(postgres/postgres_mcp_modify)
double-underscore mcp__postgres__postgres_mcp_bulk_load_csv|{"toolCall":{"name":"mcp__postgres__postgres_mcp_bulk_load_csv","args":{}}}|deny|["decision","reason"]|mcp__postgres__postgres_mcp_bulk_load_csv
colon-prefixed postgres:postgres_mcp_add_connection|{"toolCall":{"name":"postgres:postgres_mcp_add_connection","args":{}}}|deny|["decision","reason"]|postgres:postgres_mcp_add_connection
fallback tool_name field|{"tool_name":"postgres_mcp_modify"}|deny|["decision","reason"]|postgres_mcp_modify
read-only postgres_mcp_query|{"toolCall":{"name":"postgres_mcp_query","args":{}}}|allow|["decision"]|
read-only prefixed mcp(postgres/postgres_mcp_list_tables)|{"toolCall":{"name":"mcp(postgres/postgres_mcp_list_tables)","args":{}}}|allow|["decision"]|
unrelated read_file|{"toolCall":{"name":"read_file","args":{}}}|allow|["decision"]|
unrelated run_command|{"toolCall":{"name":"run_command","args":{}}}|allow|["decision"]|
lazy call_mcp_tool postgres_mcp_modify (toolCall.args)|{"toolCall":{"name":"call_mcp_tool","args":{"ServerName":"postgres","ToolName":"postgres_mcp_modify","Arguments":{}}}}|deny|["decision","reason"]|postgres_mcp_modify
lazy call_mcp_tool postgres_mcp_bulk_load_csv (toolCall.arguments)|{"toolCall":{"name":"call_mcp_tool","arguments":{"ServerName":"postgres","ToolName":"postgres_mcp_bulk_load_csv","Arguments":{}}}}|deny|["decision","reason"]|postgres_mcp_bulk_load_csv
lazy call_mcp_tool postgres_mcp_add_connection (tool_input)|{"tool_name":"call_mcp_tool","tool_input":{"ServerName":"postgres","ToolName":"postgres_mcp_add_connection","Arguments":{}}}|deny|["decision","reason"]|postgres_mcp_add_connection
lazy call_mcp_tool missing ToolName|{"toolCall":{"name":"call_mcp_tool","args":{"ServerName":"postgres"}}}|deny|["decision","reason"]|Invalid PreToolUse payload
lazy call_mcp_tool empty ToolName|{"toolCall":{"name":"call_mcp_tool","args":{"ToolName":""}}}|deny|["decision","reason"]|Invalid PreToolUse payload
lazy call_mcp_tool non-string ToolName|{"toolCall":{"name":"call_mcp_tool","args":{"ToolName":123}}}|deny|["decision","reason"]|Invalid PreToolUse payload
lazy call_mcp_tool allowed postgres_mcp_query|{"toolCall":{"name":"call_mcp_tool","args":{"ServerName":"postgres","ToolName":"postgres_mcp_query","Arguments":{}}}}|allow|["decision"]|
lazy call_mcp_tool allowed memory_query|{"toolCall":{"name":"call_mcp_tool","args":{"ServerName":"ai-memory","ToolName":"memory_query","Arguments":{}}}}|allow|["decision"]|
empty object JSON|{}|deny|["decision","reason"]|Invalid PreToolUse payload
missing toolCall.name|{"toolCall":{}}|deny|["decision","reason"]|Invalid PreToolUse payload
empty toolCall.name|{"toolCall":{"name":""}}|deny|["decision","reason"]|Invalid PreToolUse payload
null toolCall.name|{"toolCall":{"name":null}}|deny|["decision","reason"]|Invalid PreToolUse payload
non-string toolCall.name|{"toolCall":{"name":123}}|deny|["decision","reason"]|Invalid PreToolUse payload
empty stdin||deny|["decision","reason"]|Invalid PreToolUse payload
malformed JSON (bare word)|not json|deny|["decision","reason"]|Invalid PreToolUse payload
malformed JSON (unclosed brace)|{"toolCall":|deny|["decision","reason"]|Invalid PreToolUse payload
EOF

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
