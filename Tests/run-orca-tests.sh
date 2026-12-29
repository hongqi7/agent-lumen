#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1:---unit}" in --unit|--hooks|--mock|--live) ;; *) exit 2;; esac
mkdir -p build
tmp=$(mktemp -d build/orca-tests.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
cp Sources/AgentLumen.swift "$tmp/main.swift"
swiftc -swift-version 5 -D ORCA_TESTS "$tmp/main.swift" Tests/OrcaTests.swift -o "$tmp/check"
cp Resources/lumen-hook "$tmp/lumen-hook"
(
    cd "$tmp"
    mkdir sandbox
    export AGENT_LUMEN_HOME=sandbox
    ./check "${1:---unit}"
    if [[ "${1:---unit}" == --unit ]]; then
        ./check --ui -AppleLanguages '(en)'
        ./check --ui -AppleLanguages '(zh-Hans)'
    fi
)
