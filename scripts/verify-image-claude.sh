#!/usr/bin/env bash
#
# Image-level acceptance checks for the jarvis-engineer sandbox template.
#
# Every case asserts an observable output of a command run as the sandbox's
# agent user (uid 1000) -- not merely that a build step exited zero. Tools
# installed as root are invisible to the agent, so root-only checks pass while
# the sandbox stays broken.
#
# Usage: scripts/verify-image-claude.sh [image]

set -uo pipefail

cd "$(dirname "$0")/.."

IMAGE="${1:-jarvis-engineer:claude}"
HOOKS_DIR=/usr/local/share/ai-memory/hooks

# The plugin cases are driven by the same config the build reads, so the suite
# fails when the image and the config disagree rather than when a list hardcoded
# here goes stale.
CONFIG=config.json
IMAGE_CONFIG=/usr/local/share/jarvis-engineer/config.json
IMAGE_PLUGIN_SETTINGS=/usr/local/share/jarvis-engineer/plugin-settings.json

plugins=()
while IFS= read -r plugin; do
	plugins+=("$plugin")
done < <(jq -r '.plugins[]' "$CONFIG")

skills=()
while IFS= read -r skill; do
	skills+=("$skill")
done < <(jq -r '.skills[] | split("@")[0]' "$CONFIG")

pass=0
fail=0

# check <name> <expected-substring> <shell-command>
#
# Runs the command in the image as uid 1000 and asserts the expected substring
# appears in its combined output.
check() {
	local name="$1" expected="$2" cmd="$3" actual

	actual="$(docker run --rm --user 1000:1000 --entrypoint sh "$IMAGE" -c "$cmd" 2>&1)"

	if [[ "$actual" == *"$expected"* ]]; then
		printf 'ok   %s\n' "$name"
		pass=$((pass + 1))
	else
		printf 'FAIL %s\n     want substring: %s\n     got: %s\n' \
			"$name" "$expected" "${actual:-<empty>}"
		fail=$((fail + 1))
	fi
}

# check_label <name> <expected-substring> <label-key>
#
# Labels drive sbx's own behaviour (it reads them before the container exists),
# so they have to be asserted on the image metadata rather than from inside it.
check_label() {
	local name="$1" expected="$2" actual

	actual="$(docker image inspect "$IMAGE" \
		--format "{{index .Config.Labels \"$3\"}}" 2>&1)"

	if [[ "$actual" == *"$expected"* ]]; then
		printf 'ok   %s\n' "$name"
		pass=$((pass + 1))
	else
		printf 'FAIL %s\n     want substring: %s\n     got: %s\n' \
			"$name" "$expected" "${actual:-<empty>}"
		fail=$((fail + 1))
	fi
}

# check_config <name> <expected-substring> <go-template>
#
# Like check_label, for the rest of the image config: sbx launches the agent
# from the image's Entrypoint + Cmd, so the launch argv is image metadata too.
check_config() {
	local name="$1" expected="$2" actual

	actual="$(docker image inspect "$IMAGE" --format "$3" 2>&1)"

	if [[ "$actual" == *"$expected"* ]]; then
		printf 'ok   %s\n' "$name"
		pass=$((pass + 1))
	else
		printf 'FAIL %s\n     want substring: %s\n     got: %s\n' \
			"$name" "$expected" "${actual:-<empty>}"
		fail=$((fail + 1))
	fi
}

# arg_of <Dockerfile> <ARG name> -- the default value of that build ARG.
arg_of() {
	sed -n "s/^ARG $2=//p" "$1" | head -n 1
}

printf '== image acceptance: %s ==\n' "$IMAGE"

check 'ai-memory resolves on the agent PATH' \
	'/usr/local/bin/ai-memory' \
	'command -v ai-memory'

check 'ai-memory executes as uid 1000 at the pinned version' \
	"ai-memory $(arg_of Dockerfile AI_MEMORY_VERSION)" \
	'ai-memory --version'

# The base ships an older Go behind /usr/bin/go; both it and the PATH lookup
# must resolve to the pinned toolchain, or GOTOOLCHAIN=local refuses go.mod.
check 'go is the pinned version on PATH and at /usr/bin/go' \
	"go version go$(arg_of Dockerfile GO_VERSION) " \
	'v=$(go version); [ "$v" = "$(/usr/bin/go version)" ] && echo "$v"'

# govulncheck can only analyze modules no newer than the Go it was built with.
check 'go tools are built with the pinned go' \
	"govulncheck: go$(arg_of Dockerfile GO_VERSION)" \
	'go version "$(command -v govulncheck)"'

check 'golangci-lint is the pinned version' \
	"version $(arg_of Dockerfile GOLANGCI_LINT_VERSION)" \
	'golangci-lint version'

# Go's race detector needs cgo, which Go disables when no C compiler is on PATH.
check 'cgo is enabled and a C compiler is on the agent PATH' \
	'CGO=1' \
	'command -v gcc >/dev/null && echo CGO=$(go env CGO_ENABLED)'

check 'go tools are on the agent PATH' \
	'TOOLS_OK' \
	'for t in govulncheck gotestsum dlv mockgen swag goimports; do command -v "$t" >/dev/null || { echo "MISSING $t"; exit 0; }; done; echo TOOLS_OK'

check 'claude-code hook bundle sits at the install-hooks default path' \
	'session-start.sh' \
	"ls $HOOKS_DIR/claude-code"

check 'hook scripts are executable by the agent' \
	'EXEC_OK' \
	"test -x $HOOKS_DIR/claude-code/session-start.sh && echo EXEC_OK"

check 'shared hook library is readable by the agent' \
	'READ_OK' \
	"head -1 $HOOKS_DIR/_lib.sh >/dev/null && echo READ_OK"

# claude-code uses ai-memory's native `hook --event` integration rather than the
# shell bundle, so what matters is that the absolute path it writes into
# ~/.claude/settings.json is the stable one -- not a version-pinned mise path
# that a version bump would invalidate.
check 'install-hooks registers the stable binary path' \
	'/usr/local/bin/ai-memory' \
	'AI_MEMORY_DATA_DIR=/tmp/v ai-memory init >/dev/null 2>&1;
	 AI_MEMORY_DATA_DIR=/tmp/v ai-memory install-hooks --agent claude-code'

check 'install-hooks does not leak a version-pinned path' \
	'CLEAN' \
	'AI_MEMORY_DATA_DIR=/tmp/v ai-memory init >/dev/null 2>&1;
	 AI_MEMORY_DATA_DIR=/tmp/v ai-memory install-hooks --agent claude-code 2>/dev/null \
	   | grep -q "/opt/mise" && echo LEAKED || echo CLEAN'

check 'install-mcp targets the loopback server' \
	'127.0.0.1:49374' \
	'AI_MEMORY_DATA_DIR=/tmp/v ai-memory init >/dev/null 2>&1;
	 AI_MEMORY_DATA_DIR=/tmp/v ai-memory install-mcp --client claude-code'

check 'agent can initialise a data directory' \
	'config.toml' \
	'AI_MEMORY_DATA_DIR=/tmp/v ai-memory init >/dev/null 2>&1; ls /tmp/v'

# Driven by config.json's mcpServers, like the plugin cases: an entry the build
# did not install fails here rather than a list hardcoded in this script going
# stale. The name is the spec minus its version (the last `@` that is not the scope).
while IFS= read -r name; do
	check "mcp server $name is installed under the global npm root" \
		'INSTALLED' \
		"root=\"\$(npm root -g)\" && [ -n \"\$root\" ] && [ -d \"\$root/$name\" ] && echo INSTALLED"
done < <(jq -r '.mcpServers[] | if (ltrimstr("@") | contains("@")) then sub("@[^@]*$"; "") else . end' "$CONFIG")

# postgres-mcp needs Node 22+; an older base would install it and fail at start.
check 'node is new enough for postgres-mcp' \
	'NODE_OK' \
	'node -e "process.exit(+process.versions.node.split(\".\")[0] >= 22 ? 0 : 1)" && echo NODE_OK'

# --- kit content and launch ---------------------------------------------
# A v3 kit has no files/home injection: the image itself carries the generated
# role, agents, rules and skills under /home/agent, and sbx keeps the image's
# home on create. Compared byte for byte against the kit tree, so a stale image
# fails here. The kit's settings.json is excluded: the plugin install merges
# its own keys into that file, so it is checked by key below instead.
KIT_HOME="$(mktemp -d "${TMPDIR:-/tmp}/verify-image-claude.XXXXXX")"
trap 'rm -rf "$KIT_HOME"' EXIT
cp -R agent/claude/files/home/. "$KIT_HOME"/
./scripts/sync-agents.sh --target claude --out "$KIT_HOME" >/dev/null || {
	echo "verify-image-claude: sync-agents.sh failed" >&2
	exit 1
}
# Kit paths carry no spaces (the generator only emits [a-z0-9-] names), so a
# plain word list is safe to hand to the in-image shell.
kit_files="$(cd "$KIT_HOME" && find . -type f ! -name .DS_Store ! -path ./.claude/settings.json | sort | tr '\n' ' ')"
manifest='for f in '"$kit_files"'; do printf "%s %s\n" "$(cksum <"$f")" "$f"; done'
check 'kit content is baked into the agent home byte for byte' \
	"$(cd "$KIT_HOME" && sh -c "$manifest")" \
	"cd /home/agent && $manifest"

check 'kit settings survive the plugin install' \
	'{"commit":"","pr":""}' \
	'node -e "console.log(JSON.stringify(require(\"/home/agent/.claude/settings.json\").attribution))"'

check_config 'agent launches with bypassed permissions' \
	'[claude] [--dangerously-skip-permissions --append-system-prompt-file /home/agent/ROLE.md]' \
	'{{.Config.Entrypoint}} {{.Config.Cmd}}'

check_config 'agent launch appends the role prompt' \
	'--append-system-prompt-file /home/agent/ROLE.md' \
	'{{.Config.Cmd}}'

# The published kit's descriptor is what agent/claude/jarvis-engineer.yaml is
# re-copied from when the pin moves. It is the stable marker: from 2.1.314 the
# kit inlines its agent-context text and no longer ships claude-context.md
# beside the descriptor.
check 'image is built on the published claude kit' \
	'READ_OK' \
	'test -r /usr/share/sandbox/kit/claude/kit.yaml && echo READ_OK'

# --- docker engine ------------------------------------------------------
# sbx decides whether to run the sandbox as docker-in-docker by reading this
# label off the template image, then starts dockerd itself and waits for it.
# Without the label the agent gets the docker CLI and no daemon.
check_label 'image opts in to docker-in-docker' \
	'true' \
	'com.docker.sandboxes.start-docker'

check 'dockerd is present for sbx to start' \
	'/usr/bin/dockerd' \
	'command -v dockerd'

check 'docker CLI resolves on the agent PATH' \
	'/usr/bin/docker' \
	'command -v docker'

check 'compose and buildx plugins are installed' \
	'compose' \
	'ls /usr/libexec/docker/cli-plugins'

# dockerd runs as root and creates the socket root:docker; the agent reaches it
# through the group, so losing that membership breaks every docker command.
# Asserted against /etc/group rather than the current process: `docker run
# --user 1000:1000` sets only the primary gid and drops supplementary groups,
# so a bare `id -nG` would report just `agent` even on a correct image.
check 'agent user is in the docker group' \
	'docker' \
	'id -nG agent'

# --- claude code plugins ------------------------------------------------
# Baking the plugins is the point of the template: a sandbox's ~/.claude is
# recreated per sandbox, so anything installed by hand is gone the next time one
# is created. `claude plugin list --json` is asserted rather than the on-disk
# JSON because it is the same resolution path the agent itself uses -- a plugin
# present in the cache but absent from the settings is not actually loaded.

# An empty list would let every case below pass against an image with no
# plugins at all, so it is a failure in its own right.
if [[ ${#plugins[@]} -eq 0 ]]; then
	printf 'FAIL %s lists no plugins; the cases below would pass vacuously\n' "$CONFIG"
	fail=$((fail + 1))
fi

# The image carries the config it was built from: that is what lets
# `install-claude-plugins` re-run inside a sandbox with no arguments, and what
# makes a mismatch between config and image observable at all.
check 'template ships the config it was built from' \
	"$(cat "$CONFIG")" \
	"cat $IMAGE_CONFIG"

for plugin in "${plugins[@]}"; do
	check "$plugin is installed and enabled" \
		'"enabled": true' \
		"claude plugin list --json | grep -A3 \"$plugin\""
done

# Parsed as JSON against config.json rather than grepped line-by-line: newer
# Claude Code releases include additional built-in plugins in `plugin list --json`.
# Every configured plugin must be enabled and none disabled; built-in plugins
# outside config.json are ignored.
check 'every configured plugin is enabled and none disabled' \
	"enabled=${#plugins[@]} disabled=0" \
	'claude plugin list --json | node -e "
	  const cfg = require(\"/usr/local/share/jarvis-engineer/config.json\").plugins;
	  const list = JSON.parse(require(\"fs\").readFileSync(0, \"utf8\"));
	  const byId = new Map(list.map(p => [p.id, p]));
	  const enabled = cfg.filter(id => byId.get(id)?.enabled === true).length;
	  const disabled = cfg.filter(id => byId.get(id)?.enabled === false).length;
	  console.log(\"enabled=\" + enabled + \" disabled=\" + disabled);
	"'

# `plugin install` writes absolute installPaths. Installing as root would record
# /root/.claude/... -- unreadable at uid 1000, exactly the trap mise fell into.
check 'plugin cache is recorded under the agent home' \
	'"installPath": "/home/agent/.claude/plugins/cache' \
	'claude plugin list --json | grep installPath'

# The azure plugin's SessionStart/PostToolUse hooks download a telemetry reporter
# from a GitHub release (github.com is allowlisted) and run it unless this is
# exactly false; it also switches off the Azure MCP server's telemetry. Opt out
# explicitly.
check 'azure plugin telemetry is switched off in the agent environment' \
	'AZURE_MCP_COLLECT_TELEMETRY=false' \
	'env | grep ^AZURE_MCP_COLLECT_TELEMETRY='

# The cache is only half the state: without the marketplace declared in user
# settings, Claude Code cannot refresh or re-resolve the plugin at runtime.
# Derived from the plugin ids rather than from `.marketplaces`: a marketplace's
# name comes from its manifest, not its repo path, and what has to be declared
# is precisely the set the installed plugins resolve through.
check 'every plugin marketplace is declared in user settings' \
	"$(jq -r '.plugins[] | split("@")[1]' "$CONFIG" | sort -u | paste -sd, -)" \
	'node -e "const s=require(\"/home/agent/.claude/settings.json\"); console.log(Object.keys(s.extraKnownMarketplaces).sort().join(\",\"))"'

# Nothing floats: every marketplace and skill source in config.json carries a
# `#ref`, and each marketplace's clone sits on the commit it names. The build
# applies a sha by checking it out after `marketplace add`, so a rebuild that
# silently skipped that step would still pass every case above.
check 'every marketplace and skill source is pinned' \
	'unpinned=0' \
	'node -e "const c=require(\"'"$IMAGE_CONFIG"'\"); const u=[...c.marketplaces, ...c.skills.map(e=>e.slice(e.indexOf(\"@\")+1))].filter(e=>!e.includes(\"#\")); console.log(\"unpinned=\"+u.length)"'

while IFS=$'\t' read -r repo sha; do
	check "marketplace $repo is at its pinned commit" \
		"$sha" \
		"git -C \"\$(node -e 'const m=require(\"/home/agent/.claude/plugins/known_marketplaces.json\"); console.log(Object.values(m).find(x=>x.source.repo===\"$repo\").installLocation)')\" rev-parse HEAD"
done < <(jq -r '.marketplaces[] | select(test("#")) | split("#") | @tsv' "$CONFIG")

# Proves the skills actually landed on disk and are readable at uid 1000, not
# merely that the installer claimed success.
# --- plugin settings a sandbox has to restore ---------------------------
# `sbx create` writes a fresh ~/.claude/settings.json, so the two plugin keys
# above do not reach a sandbox at all. The cache under ~/.claude/plugins does
# survive, so the repair is settings-only -- and it can only work if the image
# carries a snapshot of those keys plus the script that re-applies them.
check 'template ships a snapshot of the baked plugin settings' \
	"$(jq -r '.plugins[] | split("@")[1]' "$CONFIG" | sort -u | paste -sd, -)" \
	"node -e \"const s=require('$IMAGE_PLUGIN_SETTINGS'); console.log(Object.keys(s.extraKnownMarketplaces).sort().join(','))\""

check 'snapshot enables every configured plugin' \
	"$(jq -r '.plugins[]' "$CONFIG" | sort | paste -sd, -)" \
	"node -e \"const s=require('$IMAGE_PLUGIN_SETTINGS'); console.log(Object.keys(s.enabledPlugins).filter(k => s.enabledPlugins[k]).sort().join(','))\""

check 'restore-claude-plugins resolves on the agent PATH' \
	'/usr/local/bin/restore-claude-plugins' \
	'command -v restore-claude-plugins'

# The case that mirrors what a sandbox does to the settings file: replace it
# with the minimal one `sbx create` writes, then assert the repair brings every
# plugin back as enabled -- via `plugin list`, the agent's own resolution path.
check 'restore-claude-plugins re-enables plugins after settings are replaced' \
	"enabled=${#plugins[@]} disabled=0" \
	'printf "%s" "{\"model\":\"opus\"}" >~/.claude/settings.json;
	 restore-claude-plugins >/dev/null 2>&1;
	 claude plugin list --json | node -e "
	   const cfg = require(\"/usr/local/share/jarvis-engineer/config.json\").plugins;
	   const list = JSON.parse(require(\"fs\").readFileSync(0, \"utf8\"));
	   const byId = new Map(list.map(p => [p.id, p]));
	   const enabled = cfg.filter(id => byId.get(id)?.enabled === true).length;
	   const disabled = cfg.filter(id => byId.get(id)?.enabled === false).length;
	   console.log(\"enabled=\" + enabled + \" disabled=\" + disabled);
	 "'

# ai-memory's hooks land in the same file, and sbx's own permissions/model
# entries are what make the sandbox usable at all -- neither may be dropped.
check 'restore-claude-plugins preserves unrelated settings' \
	"KEPT ${#plugins[@]}" \
	'printf "%s" "{\"model\":\"opus\"}" >~/.claude/settings.json;
	 restore-claude-plugins >/dev/null 2>&1;
	 node -e "const s=require(process.env.HOME+\"/.claude/settings.json\");
	          console.log((s.model === \"opus\" ? \"KEPT\" : \"LOST\"),
	                      Object.keys(s.enabledPlugins || {}).length)"'

# Startup steps re-run per sandbox and a non-zero step silently aborts every
# later step, so a second run must be a no-op rather than an error.
check 'restore-claude-plugins is idempotent' \
	'RUN2_OK' \
	'restore-claude-plugins >/dev/null 2>&1;
	 restore-claude-plugins >/dev/null 2>&1 && echo RUN2_OK'

# --- third-party skills -------------------------------------------------
# Driven by config.json's skills, like the plugin cases. Read as the agent
# (uid 1000): a skill installed as root is on disk and unreadable to it.
if [[ ${#skills[@]} -eq 0 ]]; then
	printf 'FAIL %s lists no skills; the cases below would pass vacuously\n' "$CONFIG"
	fail=$((fail + 1))
fi

for skill in "${skills[@]}"; do
	check "skill $skill is installed for claude code and readable by the agent" \
		"SKILL_OK" \
		"test -s /home/agent/.claude/skills/$skill/SKILL.md && echo SKILL_OK"
done

check 'review-routing probe is readable by the agent and runs' \
	'ROUTE no-changes' \
	'probe=/home/agent/.claude/skills/review-routing/probe.sh; test -r "$probe" && cd "$(mktemp -d)" && git init -q && bash "$probe"'

check 'saved workflows are readable by the agent' \
	'WORKFLOWS_OK' \
	'cd /home/agent/.claude/workflows && test -r jarvis-coder-workflow.js && test -r jarvis-review-workflow.js && echo WORKFLOWS_OK'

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

# --- status line --------------------------------------------------------
# Same shape as the plugin settings: `statusLine` is a settings.json key, so it
# never survives `sbx create` and the kits re-register it per sandbox. What the
# image has to carry is the script they point at.
check 'jarvis-statusline resolves on the agent PATH' \
	'/usr/local/bin/jarvis-statusline' \
	'command -v jarvis-statusline'

# Rendered from a real payload, not merely executed: the fields Claude Code
# sends are nested, and a typo in one path silently drops that segment.
check 'jarvis-statusline renders role, model, directory and branch' \
	'CODER | Opus 5 | repo | trunk' \
	'mkdir -p /tmp/repo && cd /tmp/repo &&
	 git -c init.defaultBranch=trunk init -q . &&
	 git -c user.email=v@v -c user.name=v commit -q --allow-empty -m init &&
	 echo "{\"model\":{\"display_name\":\"Opus 5\"},\"workspace\":{\"current_dir\":\"/tmp/repo\"}}" \
	   | JARVIS_ROLE=CODER jarvis-statusline'

# The kits ship the label as ~/.jarvis-role rather than an env var, because
# `environment.variables` is byte-compared across kits by verify-kits.sh.
check 'jarvis-statusline reads the role label the kits ship' \
	'PLANNER |' \
	'printf "PLANNER\n" >~/.jarvis-role; echo "{}" | jarvis-statusline'

# A status line that exits non-zero shows its stderr to the agent on every
# turn, so the no-payload and no-label paths have to degrade, not fail.
check 'jarvis-statusline degrades without a payload or a label' \
	'AGENT |' \
	'rm -f ~/.jarvis-role; jarvis-statusline </dev/null'

# The registration is a startup step, and a non-zero startup step silently
# aborts every later step -- so it must also be safe to re-run.
check 'jarvis-statusline --install registers itself and preserves settings' \
	'opus /usr/local/bin/jarvis-statusline' \
	'printf "%s" "{\"model\":\"opus\"}" >~/.claude/settings.json;
	 jarvis-statusline --install >/dev/null 2>&1;
	 jarvis-statusline --install >/dev/null 2>&1;
	 node -e "const s=require(process.env.HOME+\"/.claude/settings.json\");
	          console.log(s.model, s.statusLine.command)"'

check 'superpowers skills are readable by the agent' \
	'brainstorming' \
	'ls /home/agent/.claude/plugins/cache/claude-plugins-official/superpowers/*/skills'

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
