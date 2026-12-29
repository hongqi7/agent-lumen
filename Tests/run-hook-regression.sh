#!/bin/bash
set -euo pipefail
exec "$(dirname "$0")/run-orca-tests.sh" --hooks
