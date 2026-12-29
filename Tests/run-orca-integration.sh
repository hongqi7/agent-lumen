#!/bin/bash
set -euo pipefail
case "${1:-}" in
    --mock|--live) exec "$(dirname "$0")/run-orca-tests.sh" "$1" ;;
    *) echo "Choose --mock or --live" >&2; exit 2 ;;
esac
