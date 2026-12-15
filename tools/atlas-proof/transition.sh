#!/bin/bash
# usage: tools/atlas-proof/transition.sh <index.json> <symbol-id> <out-dir>
set -euo pipefail
cd "$(dirname "$0")/../.."
bin="${TMPDIR:-/tmp}/atlas-transition-proof"
swiftc -O -swift-version 5 -parse-as-library $(find Sources/Atlas -name '*.swift' ! -name main.swift) \
  tools/atlas-proof/transition.swift -o "$bin"
"$bin" "$@"
