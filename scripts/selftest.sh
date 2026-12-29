#!/bin/bash
# Compiles the pure (Foundation-only) model code with Tests/selftest and runs it.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
OUT="$WORK/gauge-selftest"
swiftc -O -o "$OUT" Sources/Gauge/{Parse,CreditHistory,WeeklyStatus}.swift Tests/selftest/*.swift
TMPDIR="$WORK/" "$OUT"
