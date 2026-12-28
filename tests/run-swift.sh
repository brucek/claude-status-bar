#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"; trap 'rm -rf "$out"' EXIT
swiftc -parse-as-library Sources/DesktopSessions.swift tests/DesktopSessionsTests.swift -o "$out/t"
"$out/t"
