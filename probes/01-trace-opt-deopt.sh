#!/usr/bin/env bash
set -Eeuo pipefail
command -v node >/dev/null 2>&1 || { echo "SKIP: node not found"; exit 0; }
node -v
node --trace-opt --trace-deopt -e '
  function readX(o) { return o.x + 1; }
  for (let i = 0; i < 50000; i++) readX({ x: i });
  readX({ y: 1, x: 2 }); // shape change triggers deopt
' 2>&1 | grep -iE 'readX|deopt|opt' | head -n 15 || true
