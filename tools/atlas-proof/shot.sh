#!/bin/bash
# usage: tools/atlas-proof/shot.sh <index.json> <out.png> [--focus <id>] [--expand <n>] [--at <id>] [--scale <s>]
set -euo pipefail
cd "$(dirname "$0")/../.."
bin="${TMPDIR:-/tmp}/atlas-shot"
if [[ ! -x "$bin" || -n "$(find Sources/Atlas tools/atlas-proof/shot.swift -newer "$bin" -print -quit)" ]]; then
  swiftc -O -swift-version 5 -parse-as-library $(find Sources/Atlas -name '*.swift' ! -name main.swift) \
    tools/atlas-proof/shot.swift -o "$bin"
fi
"$bin" "$@"
