#!/usr/bin/env bash
#
# Run the Swift test suites.
#
# `swift test` finds its own test framework when Xcode is installed. With only
# the Command Line Tools — which is enough to build and run everything else
# here — swift-testing ships in the CLT but SwiftPM does not wire up the search
# paths for it, so they are supplied explicitly below.
#
# usage: test-host.sh [swift test arguments...]

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEVELOPER_DIR="$(xcode-select -p)"

FRAMEWORKS="${DEVELOPER_DIR}/Library/Developer/Frameworks"
INTEROP="${DEVELOPER_DIR}/Library/Developer/usr/lib"

ARGS=()
if [[ -d "$FRAMEWORKS" && ! -d "${DEVELOPER_DIR}/Platforms" ]]; then
  # Command Line Tools layout.
  ARGS+=(
    -Xswiftc -F -Xswiftc "$FRAMEWORKS"
    -Xlinker -F -Xlinker "$FRAMEWORKS"
    -Xlinker -rpath -Xlinker "$FRAMEWORKS"
    -Xlinker -rpath -Xlinker "$INTEROP"
  )
fi

exec swift test --package-path "${REPO_ROOT}/host" "${ARGS[@]}" "$@"
