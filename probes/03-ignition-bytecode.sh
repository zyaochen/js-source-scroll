#!/usr/bin/env bash
set -Eeuo pipefail
command -v node >/dev/null 2>&1 || { echo "SKIP: node not found"; exit 0; }
node -v
node --print-bytecode --print-bytecode-filter=addPair -e '
  function addPair(a, b) { return a + b * 2; }
  addPair(3, 4);
' 2>&1 | head -n 25
