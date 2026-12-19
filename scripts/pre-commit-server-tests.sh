#!/usr/bin/env bash
# The pre-commit hook's server tests: the Vitest files related to the staged server paths.
#
#   scripts/pre-commit-server-tests.sh <path relative to server/>...
#
# Run it from inside the checkout being committed: that checkout's server is tested, whichever
# checkout this script itself lives in (the hook may call the main checkout's copy).
#
# A source file deep in the server pulls a hundred or more files, most of them durable and
# integration suites that start real servers, so this is a heavy server run. It takes the one
# machine-wide `server-full` slot (scripts/heavy.sh): several worktrees committing at once, each
# fanning out 8 Vitest workers next to a full suite, starved one another until single tests ran
# past their limits. A commit waits for the slot instead.
#
# The hook (`<git common dir>/hooks/pre-commit`, local to the machine) unsets Git's
# repository-local variables before calling this, so tests that build fixture repositories
# cannot write into the checkout being committed.
set -euo pipefail
[[ $# -ge 1 ]] || { echo "usage: pre-commit-server-tests.sh <server-relative path>..." >&2; exit 2; }
heavy="$(cd "$(dirname "$0")" && pwd)/heavy.sh"
cd "$(git rev-parse --show-toplevel)/server"
OPPI_LOG_LEVEL=error exec "$heavy" server-full -- \
  npx vitest related --run --passWithNoTests --silent=passed-only --reporter=dot "$@"
