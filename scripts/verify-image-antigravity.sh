#!/usr/bin/env bash
#
# Image-level acceptance checks for the jarvis-engineer-antigravity sandbox template.
#
# Same rules as verify-image-claude.sh and verify-image-codex.sh: every case
# asserts an observable output of a command run as the sandbox's agent user
# (uid 1000), not merely that a build step exited zero. The Claude-only cases
# (plugins, status line) and Codex-only cases (trust-codex-hooks) have no
# Antigravity counterpart and are asserted absent instead.
#
# Usage: scripts/verify-image-antigravity.sh [image]

set -uo pipefail

cd "$(dirname "$0")/.."

IMAGE="${1:-jarvis-engineer:antigravity}"
HOOKS_DIR=/usr/local/share/ai-memory/hooks
AGY=/home/agent/.local/bin/agy

pass=0
fail=0

# arg_of <Dockerfile> <ARG name> -- the default value of that build ARG.
arg_of() {
	sed -n "s/^ARG $2=//p" "$1" | head -n 1
}

AI_MEMORY_VERSION="$(arg_of Dockerfile AI_MEMORY_VERSION)"
GOLANGCI_LINT_VERSION="$(arg_of Dockerfile GOLANGCI_LINT_VERSION)"
GO_VERSION="$(arg_of Dockerfile GO_VERSION)"

# report <name> <expected-substring> <actual>
report() {
	if [[ -n "$2" && "$3" == *"$2"* ]]; then
		printf 'ok   %s\n' "$1"
		pass=$((pass + 1))
	else
		printf 'FAIL %s\n     want substring: %s\n     got: %s\n' \
			"$1" "${2:-<empty>}" "${3:-<empty>}"
		fail=$((fail + 1))
	fi
}

# check <name> <expected-substring> <shell-command>
#
# Runs the command in the image as uid 1000 and asserts the expected substring
# appears in its combined output.
check() {
	report "$1" "$2" "$(docker run --rm --user 1000:1000 --entrypoint sh "$IMAGE" -c "$3" 2>&1)"
}

# check_label <name> <expected-substring> <label-key>
#
# Labels drive sbx's own behaviour (it reads them before the container exists),
# so they have to be asserted on the image metadata rather than from inside it.
check_label() {
	report "$1" "$2" "$(docker image inspect "$IMAGE" --format "{{index .Config.Labels \"$3\"}}" 2>&1)"
}

# check_config <name> <expected-substring> <go-template>
#
# sbx launches the agent from the image's Entrypoint + Cmd, so the launch argv
# is image metadata too.
check_config() {
	report "$1" "$2" "$(docker image inspect "$IMAGE" --format "$3" 2>&1)"
}

printf '== image acceptance: %s ==\n' "$IMAGE"

# --- kit content and launch ---------------------------------------------
# A v3 kit has no files/home injection: the image carries the generated agents,
# rules index, skills and full rules under /home/agent, and sbx keeps the
# image's home on create. Compared byte for byte with the kit tree. Kit paths
# carry no spaces (the generator only emits [a-z0-9-] names).
KIT_HOME="$(mktemp -d "${TMPDIR:-/tmp}/verify-image-antigravity.XXXXXX")"
trap 'rm -rf "$KIT_HOME"' EXIT
cp -R agent/antigravity/files/home/. "$KIT_HOME"/
./scripts/sync-agents.sh --target antigravity --out "$KIT_HOME" >/dev/null || {
	echo "verify-image-antigravity: sync-agents.sh failed" >&2
	exit 1
}
kit_files="$(cd "$KIT_HOME" && find . -type f ! -name .DS_Store | sort | tr '\n' ' ')"
manifest='for f in '"$kit_files"'; do printf "%s %s\n" "$(cksum <"$f")" "$f"; done'
report 'kit content is baked into the agent home byte for byte' \
	"$(cd "$KIT_HOME" && sh -c "$manifest")" \
	"$(docker run --rm --user 1000:1000 --entrypoint sh "$IMAGE" -c "cd /home/agent && $manifest" 2>&1)"

# Unlike Claude and Codex, the published Antigravity image has Entrypoint
# ["tini", "--"] and puts `agy --dangerously-skip-permissions` in Cmd (spike S1),
# so the antigravity stage sets the full launch Cmd with `--agent jarvis-engineer`.
check_config 'image keeps tini as Entrypoint' \
	'[tini --]' \
	'{{.Config.Entrypoint}}'

check_config 'agent launch skips permissions and selects jarvis-engineer' \
	'[agy --dangerously-skip-permissions --agent jarvis-engineer]' \
	'{{.Config.Cmd}}'

# --- agy CLI & agents ---------------------------------------------------
check 'agy executes as uid 1000' \
	'AGY_OK' \
	"test -x $AGY && [ -n \"\$($AGY --version 2>&1)\" ] && echo AGY_OK"

check 'agy agents discovers the orchestrator and specialized reviewers' \
	'AGENTS_OK' \
	"out=\"\$($AGY agents 2>&1)\";
	 for a in jarvis-engineer jarvis-security-reviewer jarvis-code-reviewer jarvis-database-reviewer; do
	   printf '%s\n' \"\$out\" | grep -q \"\$a\" || { echo \"MISSING \$a\"; exit 0; }
	 done;
	 echo AGENTS_OK"

# --- ai-memory ----------------------------------------------------------
check 'ai-memory resolves on the agent PATH' \
	'/usr/local/bin/ai-memory' \
	'command -v ai-memory'

check 'ai-memory is the pinned version' \
	"ai-memory $AI_MEMORY_VERSION" \
	'ai-memory --version'

check 'antigravity-cli hook bundle sits at the install-hooks default path' \
	'session-start.sh' \
	"ls $HOOKS_DIR/antigravity-cli"

check 'antigravity-cli hook scripts are executable by the agent' \
	'EXEC_OK' \
	"test -x $HOOKS_DIR/antigravity-cli/session-start.sh && echo EXEC_OK"

# install-hooks writes the absolute path of its own executable into
# ~/.gemini/config/hooks.json; it must be the stable copy, not the mise install
# that a version bump would remove.
check 'install-hooks writes the stable binary path into hooks.json' \
	'/usr/local/bin/ai-memory' \
	'AI_MEMORY_DATA_DIR=/tmp/v ai-memory init >/dev/null 2>&1;
	 AI_MEMORY_DATA_DIR=/tmp/v ai-memory install-hooks --agent antigravity-cli --apply >/dev/null 2>&1;
	 cat ~/.gemini/config/hooks.json'

check 'install-hooks does not leak a version-pinned path' \
	'CLEAN' \
	'AI_MEMORY_DATA_DIR=/tmp/v ai-memory init >/dev/null 2>&1;
	 AI_MEMORY_DATA_DIR=/tmp/v ai-memory install-hooks --agent antigravity-cli --apply >/dev/null 2>&1;
	 grep -q "/opt/mise" ~/.gemini/config/hooks.json && echo LEAKED || echo CLEAN'

# Startup and install hooks share ~/.gemini/config/mcp_config.json, so
# registration has to merge into it, idempotently, keeping existing servers.
check 'install-mcp merges into mcp_config.json, idempotently, keeping other servers' \
	'MERGE_OK' \
	'mkdir -p ~/.gemini/config;
	 printf "{\"mcpServers\":{\"x\":{\"command\":\"true\"}}}\n" >~/.gemini/config/mcp_config.json;
	 AI_MEMORY_DATA_DIR=/tmp/v ai-memory init >/dev/null 2>&1;
	 AI_MEMORY_DATA_DIR=/tmp/v ai-memory install-mcp --client antigravity-cli --apply >/dev/null 2>&1;
	 AI_MEMORY_DATA_DIR=/tmp/v ai-memory install-mcp --client antigravity-cli --apply >/dev/null 2>&1;
	 jq -e "((.mcpServers[\"ai-memory\"] | tostring) | contains(\"127.0.0.1:49374/mcp\")) and (.mcpServers.x.command == \"true\")" ~/.gemini/config/mcp_config.json >/dev/null && echo MERGE_OK'

check 'agent can initialise a data directory' \
	'config.toml' \
	'AI_MEMORY_DATA_DIR=/tmp/v ai-memory init >/dev/null 2>&1; ls /tmp/v'

# --- postgres read-only PreToolUse hook ---------------------------------
check 'jarvis-agy-deny-pg-writes resolves on the agent PATH' \
	'/usr/local/bin/jarvis-agy-deny-pg-writes' \
	'command -v jarvis-agy-deny-pg-writes'

check 'jarvis-agy-deny-pg-writes denies postgres_mcp_modify' \
	'DENY_OK' \
	'printf "{\"toolCall\":{\"name\":\"postgres_mcp_modify\",\"args\":{}}}" | jarvis-agy-deny-pg-writes | jq -e ".decision == \"deny\"" >/dev/null && echo DENY_OK'

check 'jarvis-agy-deny-pg-writes denies mcp(postgres/postgres_mcp_bulk_load_csv)' \
	'DENY_OK' \
	'printf "{\"toolCall\":{\"name\":\"mcp(postgres/postgres_mcp_bulk_load_csv)\",\"args\":{}}}" | jarvis-agy-deny-pg-writes | jq -e ".decision == \"deny\"" >/dev/null && echo DENY_OK'

check 'jarvis-agy-deny-pg-writes denies postgres_mcp_add_connection' \
	'DENY_OK' \
	'printf "{\"toolCall\":{\"name\":\"postgres_mcp_add_connection\",\"args\":{}}}" | jarvis-agy-deny-pg-writes | jq -e ".decision == \"deny\"" >/dev/null && echo DENY_OK'

check 'jarvis-agy-deny-pg-writes allows postgres_mcp_query' \
	'ALLOW_OK' \
	'printf "{\"toolCall\":{\"name\":\"postgres_mcp_query\",\"args\":{}}}" | jarvis-agy-deny-pg-writes | jq -e ".decision == \"allow\"" >/dev/null && echo ALLOW_OK'

check 'jarvis-agy-deny-pg-writes allows read_file' \
	'ALLOW_OK' \
	'printf "{\"toolCall\":{\"name\":\"read_file\",\"args\":{}}}" | jarvis-agy-deny-pg-writes | jq -e ".decision == \"allow\"" >/dev/null && echo ALLOW_OK'

check 'jarvis-agy-deny-pg-writes fails closed on invalid JSON' \
	'DENY_OK' \
	'printf "not-json" | jarvis-agy-deny-pg-writes | jq -e ".decision == \"deny\"" >/dev/null && echo DENY_OK'

# --- third-party skills -------------------------------------------------
# Driven by config.json's skills, read from the copy inside the image (this
# script needs only docker, not jq). Antigravity reads ~/.gemini/config/skills,
# and the check runs as the agent (uid 1000): a skill installed as root is on
# disk and unreadable to it.
check 'every skills entry is installed for antigravity and readable by the agent' \
	'SKILLS_OK' \
	"node -e '
	  const fs = require(\"fs\");
	  const cfg = JSON.parse(fs.readFileSync(\"/usr/local/share/jarvis-engineer/config.json\", \"utf8\"));
	  const list = cfg.skills || [];
	  if (list.length === 0) { console.log(\"EMPTY_LIST\"); process.exit(0); }
	  for (const entry of list) {
	    const name = entry.split(\"@\")[0];
	    try { fs.accessSync(process.env.HOME + \"/.gemini/config/skills/\" + name + \"/SKILL.md\", fs.constants.R_OK); }
	    catch (e) { console.log(\"MISSING \" + name); process.exit(0); }
	  }
	  console.log(\"SKILLS_OK\");
	'"

check 'review-routing probe is readable by the agent and runs' \
	'ROUTE no-changes' \
	'probe=/home/agent/.gemini/config/skills/review-routing/probe.sh; test -r "$probe" && cd "$(mktemp -d)" && git init -q && bash "$probe"'

check 'install-agent-skills resolves on the agent PATH' \
	'/usr/local/bin/install-agent-skills' \
	'command -v install-agent-skills'

check 'install-agent-skills rejects an unknown agent' \
	'usage: install-agent-skills' \
	'install-agent-skills nobody 2>&1'

check 'zap-api-scan resolves on the agent PATH' \
	'/usr/local/bin/zap-api-scan' \
	'command -v zap-api-scan'

check 'zap-api-scan prints its usage' \
	'Usage: zap-api-scan.sh -t TARGET' \
	'zap-api-scan -h'

# zap-api-scan is a REST client of the host's ZAP daemon: it needs curl and jq,
# and without ZAP_URL it skips with exit 78 and makes no network call.
check 'jq resolves and runs on the agent PATH' \
	'jq-' \
	'jq --version'

check 'curl resolves and runs on the agent PATH' \
	'curl ' \
	'curl --version'

check 'zap-api-scan without ZAP_URL exits 78' \
	'exit=78' \
	'env -u ZAP_URL zap-api-scan -t http://localhost:1/x -f openapi 2>&1; echo "exit=$?"'

check 'zap-api-scan without ZAP_URL says ZAP is not configured' \
	'ZAP is not configured' \
	'env -u ZAP_URL zap-api-scan -t http://localhost:1/x -f openapi 2>&1; echo "exit=$?"'

# --- tools --------------------------------------------------------------
# The base ships an older Go behind /usr/bin/go; both it and the PATH lookup
# must resolve to the pinned toolchain, or GOTOOLCHAIN=local refuses go.mod.
check 'go is the pinned version on PATH and at /usr/bin/go' \
	"go version go$GO_VERSION " \
	'v=$(go version); [ "$v" = "$(/usr/bin/go version)" ] && echo "$v"'

# govulncheck can only analyze modules no newer than the Go it was built with.
check 'go tools are built with the pinned go' \
	"govulncheck: go$GO_VERSION" \
	'go version "$(command -v govulncheck)"'

check 'golangci-lint is the pinned version' \
	"version $GOLANGCI_LINT_VERSION" \
	'golangci-lint version'

# Go's race detector needs cgo, which Go disables when no C compiler is on PATH.
check 'cgo is enabled and a C compiler is on the agent PATH' \
	'CGO=1' \
	'command -v gcc >/dev/null && echo CGO=$(go env CGO_ENABLED)'

check 'go tools are on the agent PATH' \
	'TOOLS_OK' \
	'for t in govulncheck gotestsum dlv mockgen swag goimports; do command -v "$t" >/dev/null || { echo "MISSING $t"; exit 0; }; done; echo TOOLS_OK'

# Driven by config.json's mcpServers, read from the copy inside the image.
# Uses `npm root -g` rather than a hardcoded prefix so base-image layout
# differences do not cause false failures.
check 'every mcpServers entry is installed under the global npm root' \
	'MCP_OK' \
	'root="$(npm root -g)";
	 node -e "
	   const fs = require(\"fs\");
	   const root = process.argv[1];
	   const cfg = JSON.parse(fs.readFileSync(\"/usr/local/share/jarvis-engineer/config.json\", \"utf8\"));
	   const list = cfg.mcpServers || [];
	   if (list.length === 0) { console.log(\"EMPTY_LIST\"); process.exit(0); }
	   for (const spec of list) {
	     const name = spec.slice(1).includes(\"@\") ? spec.replace(/@[^@]*\$/, \"\") : spec;
	     if (!fs.existsSync(root + \"/\" + name)) { console.log(\"MISSING \" + name); process.exit(0); }
	   }
	   console.log(\"MCP_OK\");
	 " "$root"'

# postgres-mcp needs Node 22+; an older base would install it and fail at start.
check 'node is new enough for postgres-mcp' \
	'NODE_OK' \
	'node -e "process.exit(+process.versions.node.split(\".\")[0] >= 22 ? 0 : 1)" && echo NODE_OK'

check 'azure telemetry is switched off in the agent environment' \
	'AZURE_MCP_COLLECT_TELEMETRY=false' \
	'env | grep ^AZURE_MCP_COLLECT_TELEMETRY='

check 'image carries no Claude-only or Codex-only helpers' \
	'CLEAN' \
	'for h in restore-claude-plugins jarvis-statusline trust-codex-hooks; do
	   command -v "$h" >/dev/null 2>&1 && { echo "FOUND $h"; exit 0; }
	 done;
	 echo CLEAN'

# --- docker engine ------------------------------------------------------
check_label 'image opts in to docker-in-docker' \
	'true' \
	'com.docker.sandboxes.start-docker'

check 'dockerd is present for sbx to start' \
	'/usr/bin/dockerd' \
	'command -v dockerd'

check 'docker CLI resolves on the agent PATH' \
	'/usr/bin/docker' \
	'command -v docker'

check 'buildx plugin is installed' \
	'buildx' \
	'ls /usr/libexec/docker/cli-plugins'

check 'compose plugin is installed' \
	'compose' \
	'ls /usr/libexec/docker/cli-plugins'

# Asserted against /etc/group rather than the current process: `docker run
# --user 1000:1000` drops supplementary groups (see verify-image-claude.sh).
# A sentinel rather than the bare group name: `docker` also appears in the
# error text of a docker run that never started.
check 'agent user is in the docker group' \
	'IN_DOCKER_GROUP' \
	'id -nG agent | tr " " "\n" | grep -qx docker && echo IN_DOCKER_GROUP'

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
