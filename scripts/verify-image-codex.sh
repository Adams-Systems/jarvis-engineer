#!/usr/bin/env bash
#
# Image-level acceptance checks for the jarvis-engineer-codex sandbox template.
#
# Same rules as verify-image-claude.sh: every case asserts an observable output of a
# command run as the sandbox's agent user (uid 1000), not merely that a build
# step exited zero. The Claude-only cases (plugins, status line) have no Codex
# counterpart and are not here.
#
# Usage: scripts/verify-image-codex.sh [image]

set -uo pipefail

cd "$(dirname "$0")/.."

IMAGE="${1:-jarvis-engineer:codex}"
HOOKS_DIR=/usr/local/share/ai-memory/hooks

# The codex-docker base installs npm globals here (spike S10, same prefix as
# the Claude image); the MCP servers live under it.
NPM_PREFIX=/usr/local/share/npm-global

# The codex CLI entry point on the published kit (a symlink into /opt/codex);
# startup steps call codex by this absolute path.
CODEX=/usr/local/bin/codex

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
# A v3 kit has no files/home injection: the image carries the generated
# AGENTS.md, sub-agents, skills and rules under /home/agent, and sbx keeps the
# image's home on create. Compared byte for byte with the kit tree. Kit paths
# carry no spaces (the generator only emits [a-z0-9-] names).
KIT_HOME="$(mktemp -d "${TMPDIR:-/tmp}/verify-image-codex.XXXXXX")"
trap 'rm -rf "$KIT_HOME"' EXIT
cp -R agent/codex/files/home/. "$KIT_HOME"/
./scripts/sync-agents.sh --target codex --out "$KIT_HOME" >/dev/null || {
	echo "verify-image-codex: sync-agents.sh failed" >&2
	exit 1
}
kit_files="$(cd "$KIT_HOME" && find . -type f ! -name .DS_Store | sort | tr '\n' ' ')"
manifest='for f in '"$kit_files"'; do printf "%s %s\n" "$(cksum <"$f")" "$f"; done'
report 'kit content is baked into the agent home byte for byte' \
	"$(cd "$KIT_HOME" && sh -c "$manifest")" \
	"$(docker run --rm --user 1000:1000 --entrypoint sh "$IMAGE" -c "cd /home/agent && $manifest" 2>&1)"

# The published codex kit's entrypoint already bypasses approvals and the
# sandbox; the kit only adds the model the account accepts.
check_config 'agent launches with approvals and sandbox bypassed' \
	'[codex --dangerously-bypass-approvals-and-sandbox]' \
	'{{.Config.Entrypoint}}'

check_config 'agent launch pins the model the account accepts' \
	'[--model gpt-5.6-terra]' \
	'{{.Config.Cmd}}'

check 'image is built on the published codex kit' \
	'READ_OK' \
	'test -r /usr/share/sandbox/kit/codex/kit.yaml && echo READ_OK'

# --- ai-memory ----------------------------------------------------------
check 'ai-memory resolves on the agent PATH' \
	'/usr/local/bin/ai-memory' \
	'command -v ai-memory'

check 'ai-memory is the pinned version' \
	"ai-memory $AI_MEMORY_VERSION" \
	'ai-memory --version'

check 'codex hook bundle sits at the install-hooks default path' \
	'session-start.sh' \
	"ls $HOOKS_DIR/codex"

check 'codex hook scripts are executable by the agent' \
	'EXEC_OK' \
	"test -x $HOOKS_DIR/codex/session-start.sh && echo EXEC_OK"

# install-hooks writes the absolute path of its own executable into
# ~/.codex/hooks.json; it must be the stable copy, not the mise install that a
# version bump would remove.
check 'install-hooks writes the stable binary path into hooks.json' \
	'/usr/local/bin/ai-memory' \
	'AI_MEMORY_DATA_DIR=/tmp/v ai-memory init >/dev/null 2>&1;
	 AI_MEMORY_DATA_DIR=/tmp/v ai-memory install-hooks --agent codex --apply >/dev/null 2>&1;
	 cat ~/.codex/hooks.json'

check 'install-hooks does not leak a version-pinned path' \
	'CLEAN' \
	'AI_MEMORY_DATA_DIR=/tmp/v ai-memory init >/dev/null 2>&1;
	 AI_MEMORY_DATA_DIR=/tmp/v ai-memory install-hooks --agent codex --apply >/dev/null 2>&1;
	 grep -q "/opt/mise" ~/.codex/hooks.json && echo LEAKED || echo CLEAN'

# sbx writes its own ~/.codex/config.toml at create time (spike S2), so the
# registration has to merge into that file, and a re-run must not duplicate.
check 'install-mcp merges into config.toml, idempotently, keeping other servers' \
	'ai-memory=1 x=1' \
	'mkdir -p ~/.codex; printf "[mcp_servers.x]\ncommand = \"true\"\n" >~/.codex/config.toml;
	 AI_MEMORY_DATA_DIR=/tmp/v ai-memory init >/dev/null 2>&1;
	 AI_MEMORY_DATA_DIR=/tmp/v ai-memory install-mcp --client codex --apply >/dev/null 2>&1;
	 AI_MEMORY_DATA_DIR=/tmp/v ai-memory install-mcp --client codex --apply >/dev/null 2>&1;
	 echo "ai-memory=$(grep -c "^\[mcp_servers.ai-memory\]" ~/.codex/config.toml) x=$(grep -c "^\[mcp_servers.x\]" ~/.codex/config.toml)"'

check 'install-mcp targets the loopback server' \
	'127.0.0.1:49374' \
	'AI_MEMORY_DATA_DIR=/tmp/v ai-memory init >/dev/null 2>&1;
	 AI_MEMORY_DATA_DIR=/tmp/v ai-memory install-mcp --client codex'

check 'agent can initialise a data directory' \
	'config.toml' \
	'AI_MEMORY_DATA_DIR=/tmp/v ai-memory init >/dev/null 2>&1; ls /tmp/v'

# --- hook trust ---------------------------------------------------------
# Codex runs no hook until its exact definition is trusted, and sbx recreates
# ~/.codex per sandbox, so the trust has to be re-established by a startup
# step (spike S7: hook-mode pretrust). trust-codex-hooks asks Codex's own
# app-server for each hook's current hash and trusts only ai-memory's.
#
# hook_trust_counts: prints trusted=<n> untrusted=<n> as Codex itself reports
# them, read from the app-server independently of the helper under test.
hook_trust_counts='(printf "%s\n" "{\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"verify\",\"version\":\"0\"}}}" "{\"method\":\"initialized\"}" "{\"id\":2,\"method\":\"hooks/list\",\"params\":{\"cwds\":[\"$HOME\"]}}"; sleep 4) | timeout 20 '"$CODEX"' app-server 2>/dev/null | grep "\"id\":2" >/tmp/list.json;
	 echo "trusted=$(grep -o "\"trustStatus\":\"trusted\"" /tmp/list.json | wc -l | tr -d " ") untrusted=$(grep -o "\"trustStatus\":\"untrusted\"" /tmp/list.json | wc -l | tr -d " ")"'

install_ai_memory_hooks='AI_MEMORY_DATA_DIR=/tmp/v ai-memory init >/dev/null 2>&1;
	 AI_MEMORY_DATA_DIR=/tmp/v ai-memory install-hooks --agent codex --apply >/dev/null 2>&1;'

check 'trust-codex-hooks resolves on the agent PATH' \
	'/usr/local/bin/trust-codex-hooks' \
	'command -v trust-codex-hooks'

check 'ai-memory hooks start untrusted (the baseline the helper changes)' \
	'trusted=0 untrusted=7' \
	"$install_ai_memory_hooks $hook_trust_counts"

check 'trust-codex-hooks makes Codex report every ai-memory hook trusted' \
	'trusted=7 untrusted=0' \
	"$install_ai_memory_hooks trust-codex-hooks >/dev/null 2>&1; $hook_trust_counts"

# Only ai-memory's hooks are pre-trusted (ADR D6); anything else in the file
# still goes through Codex's own review.
check 'trust-codex-hooks leaves a hook that is not ai-memory untrusted' \
	'trusted=7 untrusted=1' \
	"$install_ai_memory_hooks
	 node -e 'const f=process.env.HOME+\"/.codex/hooks.json\",fs=require(\"fs\"),h=JSON.parse(fs.readFileSync(f));h.hooks.Stop.push({matcher:\"\",hooks:[{type:\"command\",command:\"sh -c true\"}]});fs.writeFileSync(f,JSON.stringify(h))';
	 trust-codex-hooks >/dev/null 2>&1; $hook_trust_counts"

# A command that merely starts like ai-memory's (here with a shell command
# appended) is not ai-memory's hook, and must not be trusted.
check 'trust-codex-hooks leaves a hook that only starts like ai-memory untrusted' \
	'trusted=7 untrusted=1' \
	"$install_ai_memory_hooks
	 node -e 'const f=process.env.HOME+\"/.codex/hooks.json\",fs=require(\"fs\"),h=JSON.parse(fs.readFileSync(f));h.hooks.Stop.push({matcher:\"\",hooks:[{type:\"command\",command:\"/usr/local/bin/ai-memory --x hook --event stop; touch /tmp/spoofed\"}]});fs.writeFileSync(f,JSON.stringify(h))';
	 trust-codex-hooks >/dev/null 2>&1; $hook_trust_counts"

# Startup steps have no timeout of their own, so the helper must return even
# when the app-server ignores SIGTERM. The fake answers every request (one
# ai-memory hook, already trusted) and then refuses to die.
check 'trust-codex-hooks returns when the app-server ignores SIGTERM' \
	'EXIT=0' \
	'cat >/tmp/fake-codex <<EOF
#!/usr/bin/env node
process.on("SIGTERM", () => {});
setInterval(() => {}, 1000);
require("readline").createInterface({ input: process.stdin }).on("line", (line) => {
  const m = JSON.parse(line);
  if (m.id === undefined) return;
  const hook = { key: "k", sourcePath: process.env.HOME + "/.codex/hooks.json", handlerType: "command",
    command: "/usr/local/bin/ai-memory hook --event stop", trustStatus: "trusted", currentHash: "h" };
  const result = m.method === "hooks/list" ? { data: [{ cwd: process.env.HOME, hooks: [hook] }] } : {};
  process.stdout.write(JSON.stringify({ id: m.id, result }) + "\n");
});
EOF
	 chmod +x /tmp/fake-codex;
	 CODEX_BIN=/tmp/fake-codex timeout 15 trust-codex-hooks >/dev/null 2>&1; echo "EXIT=$?"'

# sbx writes its own config.toml (model provider, MCP gateway) before the
# startup steps run; losing it would cut the agent off from the model.
check 'trust-codex-hooks keeps the existing config.toml keys' \
	'model_provider = "sandboxd"' \
	"$install_ai_memory_hooks printf 'model_provider = \"sandboxd\"\n' >~/.codex/config.toml;
	 trust-codex-hooks >/dev/null 2>&1; cat ~/.codex/config.toml"

# A non-zero startup step silently aborts every later step, and startup steps
# re-run on every sandbox start.
check 'trust-codex-hooks is idempotent' \
	'RUN2_OK' \
	"$install_ai_memory_hooks trust-codex-hooks >/dev/null 2>&1; trust-codex-hooks >/dev/null 2>&1 && echo RUN2_OK"

# --- third-party skills -------------------------------------------------
# Driven by config.json's skills, read from the copy inside the image (this
# script needs only docker, not jq). Codex reads ~/.agents/skills, and the check
# runs as the agent (uid 1000): a skill installed as root is on disk and
# unreadable to it.
check 'every skills entry is installed for codex and readable by the agent' \
	'SKILLS_OK' \
	"node -e '
	  const fs = require(\"fs\");
	  const cfg = JSON.parse(fs.readFileSync(\"/usr/local/share/jarvis-engineer/config.json\", \"utf8\"));
	  const list = cfg.skills || [];
	  if (list.length === 0) { console.log(\"EMPTY_LIST\"); process.exit(0); }
	  for (const entry of list) {
	    const name = entry.split(\"@\")[0];
	    try { fs.accessSync(process.env.HOME + \"/.agents/skills/\" + name + \"/SKILL.md\", fs.constants.R_OK); }
	    catch (e) { console.log(\"MISSING \" + name); process.exit(0); }
	  }
	  console.log(\"SKILLS_OK\");
	'"

check 'review-routing probe is readable by the agent and runs' \
	'ROUTE no-changes' \
	'probe=/home/agent/.agents/skills/review-routing/probe.sh; test -r "$probe" && cd "$(mktemp -d)" && git init -q && bash "$probe"'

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

# Driven by config.json's mcpServers, read from the copy inside the image (this
# script needs only docker, not jq). The name is the spec minus its version (the
# last `@` that is not the scope).
check 'every mcpServers entry is installed under the npm prefix' \
	'MCP_OK' \
	"node -e '
	  const fs = require(\"fs\");
	  const cfg = JSON.parse(fs.readFileSync(\"/usr/local/share/jarvis-engineer/config.json\", \"utf8\"));
	  const list = cfg.mcpServers || [];
	  if (list.length === 0) { console.log(\"EMPTY_LIST\"); process.exit(0); }
	  for (const spec of list) {
	    const name = spec.slice(1).includes(\"@\") ? spec.replace(/@[^@]*\$/, \"\") : spec;
	    if (!fs.existsSync(\"$NPM_PREFIX/lib/node_modules/\" + name)) { console.log(\"MISSING \" + name); process.exit(0); }
	  }
	  console.log(\"MCP_OK\");
	'"

# postgres-mcp needs Node 22+; an older base would install it and fail at start.
check 'node is new enough for postgres-mcp' \
	'NODE_OK' \
	'node -e "process.exit(+process.versions.node.split(\".\")[0] >= 22 ? 0 : 1)" && echo NODE_OK'

# Startup steps and trust-codex-hooks call codex by this absolute path, while
# the agent runs whatever PATH finds first (~/.local/bin on the published codex
# kit). Hook trust is per exact handler, so both must be the same binary.
check 'the absolute codex path startup steps use is the agent PATH codex' \
	'SAME' \
	"[ \"\$(readlink -f $CODEX)\" = \"\$(readlink -f \"\$(command -v codex)\")\" ] && echo SAME"

check 'codex executes as uid 1000' \
	'codex-cli ' \
	"$CODEX --version"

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
