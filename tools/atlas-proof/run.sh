#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HARNESS_SRC="$SCRIPT_DIR/Harness.swift"

SOURCE_DIR=""
OUT_DIR=""
LABEL=""
INDEX_PATH="/tmp/atlas-proof/workflows.json"
ANCHOR="apps/engine/src/index.ts#Engine.alarm"
EXTRA_ARGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --source) SOURCE_DIR="$2"; shift 2 ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    --label) LABEL="$2"; shift 2 ;;
    --index) INDEX_PATH="$2"; shift 2 ;;
    --anchor) ANCHOR="$2"; shift 2 ;;
    -h|--help)
      cat <<EOF
Usage: $0 --source <swift-source-dir> --out <output-dir> [options]

Options:
  --source <dir>       Directory containing Model.swift, Scene.swift, etc. (required)
  --out <dir>          Output directory for PNG snapshots + metrics.json (required)
  --label <name>       Label recorded in metrics.json (default: basename of --source)
  --index <path>       Atlas index JSON (default: /tmp/atlas-proof/workflows.json)
  --anchor <symbol>    Symbol anchor ID (default: apps/engine/src/index.ts#Engine.alarm)
  [extra flags]        Forwarded to Harness.swift (--width, --height, --scale, --warmup, etc.)
EOF
      exit 0
      ;;
    *) EXTRA_ARGS+=("$1"); shift ;;
  esac
done

if [[ -z "$SOURCE_DIR" || -z "$OUT_DIR" ]]; then
  echo "Error: --source and --out are required. Run with --help for usage." >&2
  exit 1
fi

if [[ ! -d "$SOURCE_DIR" ]]; then
  echo "Error: source directory does not exist: $SOURCE_DIR" >&2
  exit 1
fi

if [[ -z "$LABEL" ]]; then
  LABEL="$(basename "$SOURCE_DIR")"
fi

SOURCE_FILES=()
while IFS= read -r f; do
  [[ "$(basename "$f")" == "main.swift" ]] && continue
  SOURCE_FILES+=("$f")
done < <(find "$SOURCE_DIR" -maxdepth 1 -name '*.swift' | sort)

if [[ ${#SOURCE_FILES[@]} -eq 0 ]]; then
  echo "Error: no .swift source files found in $SOURCE_DIR" >&2
  exit 1
fi

BUILD_DIR="/tmp/atlas-proof/.harness-bin"
mkdir -p "$BUILD_DIR" "$OUT_DIR"
SAFE_LABEL="$(printf '%s' "$LABEL" | tr -cs 'A-Za-z0-9._-' '_')"
BIN_PATH="$BUILD_DIR/atlas-proof-$SAFE_LABEL"

echo "Compiling proof harness against $SOURCE_DIR ($LABEL)..." >&2
swiftc -O -swift-version 5 \
  "${SOURCE_FILES[@]}" \
  "$HARNESS_SRC" \
  -framework AppKit \
  -framework SceneKit \
  -framework Metal \
  -framework QuartzCore \
  -o "$BIN_PATH"

exec "$BIN_PATH" \
  --index "$INDEX_PATH" \
  --out "$OUT_DIR" \
  --anchor "$ANCHOR" \
  --label "$LABEL" \
  ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}
