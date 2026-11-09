#!/bin/bash
set -euo pipefail
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
source "$PROJECT_ROOT/scripts/backend-environment.sh"
BINARY="$PROJECT_ROOT/build/backend/keybase-minimalist"
if [ "$#" -gt 0 ]; then
    if [ "$#" -ne 2 ] || [ "$1" != '--binary' ]; then
        printf '%s\n' 'Usage: scripts/check-vulnerabilities.sh [--binary /path/to/backend]' >&2
        exit 2
    fi
    BINARY="$2"
fi
[ -f "$BINARY" ] && [ ! -L "$BINARY" ] || {
    printf '%s\n' 'Build a regular backend executable before scanning.' >&2
    exit 1
}
# Binary mode reads build/symbol metadata; it never executes the backend or
# accesses account state. Nonzero scanner status fails the build without an
# automatic suppression list. The advisory database is refreshed each run.
go run golang.org/x/vuln/cmd/govulncheck@v1.9.0 -mode=binary -scan=module "$BINARY"
