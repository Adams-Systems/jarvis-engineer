#!/bin/sh
#
# Antigravity PreToolUse hook that hard-denies Postgres MCP write tools
# (postgres_mcp_modify, postgres_mcp_bulk_load_csv, postgres_mcp_add_connection)
# regardless of server-name prefixing.
#
# Reads the PreToolUse JSON payload from stdin and writes strict protojson
# (only "decision", plus "reason" on deny) to stdout, always exiting 0.
# Empty or invalid JSON fails closed with a deny decision.

set -eu

payload="$(cat)"

if [ -z "$payload" ] || ! tool_name="$(printf '%s' "$payload" | jq -er 'if type == "object" then (.toolCall.name // .tool_name) else empty end | select(type == "string" and length > 0)' 2>/dev/null)"; then
	printf '{"decision":"deny","reason":"Invalid PreToolUse payload; refusing Postgres MCP write tool."}\n'
	exit 0
fi

if [ "$tool_name" = "call_mcp_tool" ]; then
	if ! tool_name="$(printf '%s' "$payload" | jq -er '(.toolCall.args.ToolName? // .toolCall.arguments.ToolName? // .tool_input.ToolName?) | select(type == "string" and length > 0)' 2>/dev/null)"; then
		printf '{"decision":"deny","reason":"Invalid PreToolUse payload; refusing call_mcp_tool with missing or invalid ToolName."}\n'
		exit 0
	fi
fi

case "$tool_name" in
*postgres_mcp_modify* | *postgres_mcp_bulk_load_csv* | *postgres_mcp_add_connection*)
	jq -cn --arg name "$tool_name" \
		'{"decision":"deny","reason":("Postgres MCP is read-only in this sandbox; write tool " + $name + " is denied.")}'
	exit 0
	;;
*)
	printf '{"decision":"allow"}\n'
	exit 0
	;;
esac
