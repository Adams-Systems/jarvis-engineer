#!/usr/bin/env bash
#
# Runs the saved Claude Code workflows' logic tests (scripts/test-workflows.js).
# No model, no shell commands from the workflows, no network: the harness stubs
# the workflow runtime (agent, parallel, phase, log, args).
#
# Usage: scripts/test-workflows.sh [filter]

set -uo pipefail

cd "$(dirname "$0")/.."

if ! command -v node >/dev/null 2>&1; then
	printf 'FAIL node is required to run the workflow tests\n'
	exit 1
fi

exec node scripts/test-workflows.js "$@"
