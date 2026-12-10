#!/usr/bin/env bash
#
# Live acceptance checks against a running Antigravity sandbox (agent/antigravity kit).
#
# The agent-neutral cases (ai-memory, MySQL, nested Docker) mirror
# verify-sandbox-codex.sh rather than sharing code: these scripts have no CI
# coverage, so keeping each self-contained avoids cross-agent regressions. The
# Antigravity cases assert what only a live sandbox shows: that the generated
# content is where agy reads it, that mcp_config.json has ai-memory/mysql/postgres
# with zero secret values written to disk, that hooks.json wires ai-memory and
# jarvis-pg-readonly, and that launch argv carries `--agent jarvis-engineer`.
#
# No case makes a model call (that costs tokens and needs Google OAuth or an
# API key); see AGENTS.md for the one manual `agy` smoke test.
#
# Usage: scripts/verify-sandbox-antigravity.sh <sandbox-name>

set -uo pipefail

cd "$(dirname "$0")/.."

KIT_HOME="$(mktemp -d "${TMPDIR:-/tmp}/verify-sandbox-antigravity.XXXXXX")"
trap 'rm -rf "$KIT_HOME"' EXIT
cp -R agent/antigravity/files/home/. "$KIT_HOME"/
./scripts/sync-agents.sh --target antigravity --out "$KIT_HOME" >/dev/null || {
	echo "verify-sandbox-antigravity: sync-agents.sh failed" >&2
	exit 1
}
AGY=/home/agent/.local/bin/agy

SANDBOX="${1:-}"
if [[ -z "$SANDBOX" ]]; then
	printf 'usage: %s <sandbox-name>\n\n' "$0" >&2
	sbx ls >&2
	exit 2
fi

pass=0
fail=0

# check <name> <expected-substring> <remote-shell-command>
check() {
	local name="$1" expected="$2" actual

	actual="$(sbx exec "$SANDBOX" -- sh -c "$3" 2>&1)"

	if [[ -n "$expected" && "$actual" == *"$expected"* ]]; then
		printf 'ok   %s\n' "$name"
		pass=$((pass + 1))
	else
		printf 'FAIL %s\n     want substring: %s\n     got: %s\n' \
			"$name" "${expected:-<empty>}" "${actual:-<empty>}"
		fail=$((fail + 1))
	fi
}

# session_args -- the argv of the agent process, read while a TTY session is
# attached (see verify-sandbox-claude.sh and verify-sandbox-codex.sh).
session_args() {
	local pid args='' i

	if script --version >/dev/null 2>&1; then
		script -qec "sbx run --name $SANDBOX" /dev/null >/dev/null 2>&1 &
	else
		script -q /dev/null sbx run --name "$SANDBOX" >/dev/null 2>&1 &
	fi
	pid=$!
	for i in $(seq 1 30); do
		args="$(sbx exec "$SANDBOX" -- sh -c 'ps -eo args | grep -E "(^|/)agy " | grep -v grep | head -n 1' 2>/dev/null)"
		[[ -n "$args" ]] && break
		sleep 1
	done
	kill "$pid" 2>/dev/null
	wait "$pid" 2>/dev/null
	printf '%s' "${args:-<no agent process>}"
}

# expect <name> <expected-substring> <actual> -- for values read on the host.
expect() {
	if [[ "$3" == *"$2"* ]]; then
		printf 'ok   %s\n' "$1"
		pass=$((pass + 1))
	else
		printf 'FAIL %s\n     want substring: %s\n     got: %s\n' "$1" "$2" "${3:-<empty>}"
		fail=$((fail + 1))
	fi
}

printf '== live Antigravity sandbox acceptance: %s ==\n' "$SANDBOX"

# Install and startup steps complete asynchronously after `sbx create` returns,
# so poll for both jarvis-pg-readonly in hooks.json and ai-memory in
# mcp_config.json rather than racing them.
printf 'waiting for install and startup steps to finish'
sbx exec "$SANDBOX" -- sh -c '
	for i in $(seq 1 60); do
		jq -e "has(\"jarvis-pg-readonly\")" /home/agent/.gemini/config/hooks.json >/dev/null 2>&1 &&
		jq -e ".mcpServers[\"ai-memory\"] != null" /home/agent/.gemini/config/mcp_config.json >/dev/null 2>&1 &&
		exit 0
		sleep 2
	done
	exit 1' >/dev/null 2>&1 && printf ' done\n\n' || printf ' TIMED OUT\n\n'

# --- ai-memory & volumes ------------------------------------------------
check 'ai-memory MCP server answers a handshake' \
	'"serverInfo":{"name":"ai-memory"' \
	'AUTH_TOKEN="$AI_MEMORY_AUTH_TOKEN"
	if [ -z "$AUTH_TOKEN" ] && [ -s "$AI_MEMORY_DATA_DIR/auth-tokens/default" ]; then
		AUTH_TOKEN=$(cat "$AI_MEMORY_DATA_DIR/auth-tokens/default")
	fi
	if [ -n "$AUTH_TOKEN" ]; then
		curl -s --max-time 10 http://127.0.0.1:49374/mcp -X POST -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" -H "Authorization: Bearer $AUTH_TOKEN" -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{},\"clientInfo\":{\"name\":\"v\",\"version\":\"0\"}}}"
	else
		curl -s --max-time 10 http://127.0.0.1:49374/mcp -X POST -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{},\"clientInfo\":{\"name\":\"v\",\"version\":\"0\"}}}"
	fi'

check 'memory store is on the persistent volume' \
	'/var/lib/ai-memory' \
	'echo "$AI_MEMORY_DATA_DIR"'

check 'memory volume is writable by the agent' \
	'agent:agent' \
	'stat -c %U:%G /var/lib/ai-memory'

check 'go caches are on the persistent volume and writable' \
	'/var/lib/go/mod agent:agent' \
	'echo "$GOMODCACHE $(stat -c %U:%G /var/lib/go)"'

check 'Antigravity state volume is writable by the agent' \
	'agent:agent' \
	'stat -c %U:%G /home/agent/.gemini/antigravity-cli'

check 'go race detector prerequisites are present' \
	'CGO=1' \
	'command -v gcc >/dev/null && echo CGO=$(go env CGO_ENABLED)'

# --- mysql --------------------------------------------------------------
check 'host mysql port is reachable from the sandbox' \
	'PORT_UP' \
	'node -e "
	  const s=require(\"net\").connect(3306,\"host.docker.internal\");
	  s.setTimeout(5000);
	  s.on(\"connect\",()=>{console.log(\"PORT_UP\");s.destroy();});
	  s.on(\"timeout\",()=>{console.log(\"TIMEOUT\");s.destroy();});
	  s.on(\"error\",e=>console.log(\"ERROR\",e.code));
	"'

# A MySQL server greets on connect; anything else means we reached a stub.
check 'the port answers as a real MySQL server' \
	'GREETING_OK' \
	'node -e "
	  const net=require(\"net\");
	  const s=net.connect(3306,\"host.docker.internal\");
	  s.setTimeout(8000);
	  s.on(\"data\",d=>{console.log(/[0-9]+\.[0-9]+\.[0-9]+/.test(d.toString(\"latin1\"))?\"GREETING_OK\":\"NO_VERSION\");s.end();});
	  s.on(\"timeout\",()=>{console.log(\"TIMEOUT\");s.destroy();});
	  s.on(\"error\",e=>console.log(\"ERROR\",e.code));
	"'

# --- antigravity MCP & hook configuration -------------------------------
check 'mcp_config.json registers ai-memory on loopback' \
	'AI_MEMORY_OK' \
	'jq -e "(.mcpServers[\"ai-memory\"] | tostring) | contains(\"127.0.0.1:49374/mcp\")" /home/agent/.gemini/config/mcp_config.json >/dev/null && echo AI_MEMORY_OK'

if sbx exec "$SANDBOX" -- sh -c '[ -n "$MYSQL_USER" ]' >/dev/null 2>&1; then
	check 'mcp_config.json registers the read-only mysql MCP server' \
		'MYSQL_OK' \
		'jq -e ".mcpServers.mysql.env.MYSQL_HOST == \"host.docker.internal\" and .mcpServers.mysql.env.ALLOW_DELETE_OPERATION == \"false\"" /home/agent/.gemini/config/mcp_config.json >/dev/null && echo MYSQL_OK'
else
	printf 'skip mysql registration case: MYSQL_USER not set in the sandbox\n'
fi

if sbx exec "$SANDBOX" -- sh -c '[ -n "$POSTGRES_MCP_CONNECTION_STRING" ]' >/dev/null 2>&1; then
	check 'mcp_config.json registers the postgres MCP server with telemetry off' \
		'POSTGRES_OK' \
		'jq -e ".mcpServers.postgres.args | index(\"--no-telemetry\") != null" /home/agent/.gemini/config/mcp_config.json >/dev/null && echo POSTGRES_OK'
else
	printf 'skip postgres registration case: POSTGRES_MCP_CONNECTION_STRING not set in the sandbox\n'
fi

if sbx exec "$SANDBOX" -- sh -c '[ -n "$ATLASSIAN_EMAIL" ] && [ -n "$ATLASSIAN_API_TOKEN" ]' >/dev/null 2>&1; then
	check 'mcp_config.json registers the Atlassian Remote MCP server with Basic auth and mode 0600' \
		'ATLASSIAN_OK' \
		'jq -e ".mcpServers.atlassian.serverUrl == \"https://mcp.atlassian.com/v2/mcp\" and (.mcpServers.atlassian.headers.Authorization | startswith(\"Basic \"))" /home/agent/.gemini/config/mcp_config.json >/dev/null &&
		 [ "$(stat -c %a /home/agent/.gemini/config/mcp_config.json)" = "600" ] &&
		 echo ATLASSIAN_OK'
else
	printf 'skip atlassian registration case: ATLASSIAN_EMAIL or ATLASSIAN_API_TOKEN not set in the sandbox\n'
fi

check 'credential keys and values are absent from mcp_config.json' \
	'CLEAN' \
	'cfg=/home/agent/.gemini/config/mcp_config.json
	 if grep -qE "\"(MYSQL_USER|MYSQL_PASS|POSTGRES_MCP_CONNECTION_STRING)\"[[:space:]]*:" "$cfg"; then
	   echo LEAKED_KEY; exit 0
	 fi
	 if [ -n "${MYSQL_USER:-}" ] && grep -qF -- "$MYSQL_USER" "$cfg"; then
	   echo LEAKED_MYSQL_USER; exit 0
	 fi
	 if [ -n "${MYSQL_PASS:-}" ] && grep -qF -- "$MYSQL_PASS" "$cfg"; then
	   echo LEAKED_MYSQL_PASS; exit 0
	 fi
	 if [ -n "${POSTGRES_MCP_CONNECTION_STRING:-}" ] && grep -qF -- "$POSTGRES_MCP_CONNECTION_STRING" "$cfg"; then
	   echo LEAKED_PG; exit 0
	 fi
	 echo CLEAN'

check 'hooks.json registers ai-memory and jarvis-pg-readonly hooks' \
	'HOOKS_OK' \
	'jq -e "has(\"ai-memory\") and (.[\"jarvis-pg-readonly\"].PreToolUse[0].hooks[0].command == \"/usr/local/bin/jarvis-agy-deny-pg-writes\")" /home/agent/.gemini/config/hooks.json >/dev/null && echo HOOKS_OK'

# --- generated content --------------------------------------------------
check 'engineer.md in the sandbox matches the kit file' \
	"$(cksum <"$KIT_HOME/.gemini/config/agents/engineer.md")" \
	'cksum </home/agent/.gemini/config/agents/engineer.md'

check 'every sub-agent markdown file is in place' \
	"$(cd "$KIT_HOME/.gemini/config/agents" && ls | sort | paste -sd ' ' -)" \
	'cd /home/agent/.gemini/config/agents && ls | sort | paste -sd " " -'

check 'jarvis-rules-index.md in the sandbox matches the kit file' \
	"$(cksum <"$KIT_HOME/.gemini/config/rules/jarvis-rules-index.md")" \
	'cksum </home/agent/.gemini/config/rules/jarvis-rules-index.md'

check 'every full rule in ~/.jarvis/rules is in place' \
	"$(cd "$KIT_HOME/.jarvis/rules" && ls | sort | paste -sd ' ' -)" \
	'cd /home/agent/.jarvis/rules && ls | sort | paste -sd " " -'

# The kit's generated skills plus the ones the image baked from config.json's
# skills. The baked names come from the config copy inside the sandbox, so this
# script needs no jq on the host.
baked_skills="$(sbx exec "$SANDBOX" -- node -e '
	const cfg = require("/usr/local/share/jarvis-engineer/config.json");
	for (const e of cfg.skills || []) console.log(e.split("@")[0]);
' 2>/dev/null | tr -d '\r')"

check 'every skill is in place under ~/.gemini/config/skills' \
	"$( (cd "$KIT_HOME/.gemini/config/skills" && ls; printf '%s\n' "$baked_skills") | grep -v '^$' | sort | paste -sd ' ' -)" \
	'cd /home/agent/.gemini/config/skills && ls | sort | paste -sd " " -'

check 'baked skills are readable by the agent' \
	'SKILLS_OK' \
	'node -e "
	  const fs = require(\"fs\");
	  const cfg = require(\"/usr/local/share/jarvis-engineer/config.json\");
	  const list = cfg.skills || [];
	  if (list.length === 0) { console.log(\"EMPTY_LIST\"); process.exit(0); }
	  for (const e of list) {
	    const n = e.split(\"@\")[0];
	    try { fs.accessSync(\"/home/agent/.gemini/config/skills/\" + n + \"/SKILL.md\", fs.constants.R_OK); }
	    catch (x) { console.log(\"MISSING \" + n); process.exit(0); }
	  }
	  console.log(\"SKILLS_OK\");
	"'

check 'agy agents discovers the orchestrator and specialized reviewers' \
	'AGENTS_OK' \
	"out=\"\$($AGY agents 2>&1)\";
	 for a in jarvis-engineer jarvis-security-reviewer jarvis-code-reviewer jarvis-database-reviewer; do
	   printf '%s\n' \"\$out\" | grep -q \"\$a\" || { echo \"MISSING \$a\"; exit 0; }
	 done;
	 echo AGENTS_OK"

# --- docker engine ------------------------------------------------------
check 'docker daemon answers the agent' \
	'Server: Docker Engine' \
	'docker version 2>&1 | grep -A1 "^Server:"'

check 'agent can build and run a container' \
	'CONTAINER_OK' \
	'docker run --rm alpine echo CONTAINER_OK 2>&1 | tail -1'

# The nested engine reports the sandbox hostname; the host's would not.
check 'daemon is the sandbox-local engine, not the host' \
	"$SANDBOX" \
	'docker info --format "{{.Name}}"'

# `compose ls` has to reach the engine; `compose version` would not.
check 'compose plugin reaches the nested engine' \
	'NAME' \
	'docker compose ls 2>&1'

# --- launch -------------------------------------------------------------
expect 'agent launches with agy --dangerously-skip-permissions --agent jarvis-engineer' \
	'agy --dangerously-skip-permissions --agent jarvis-engineer' \
	"$(session_args)"

# --- restart ------------------------------------------------------------
# Startup steps re-run on every start against volumes that kept their state.
sbx stop "$SANDBOX" >/dev/null 2>&1
sbx start "$SANDBOX" >/dev/null 2>&1
check 'after a restart, exactly one ai-memory server runs' \
	'servers=1' \
	'for i in $(seq 1 30); do
		curl -s -o /dev/null --max-time 2 http://127.0.0.1:49374/mcp && break
		sleep 1
	done
	echo "servers=$(ps -eo args | grep -c "^ai-memory serve")"'

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
