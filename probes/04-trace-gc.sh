#!/usr/bin/env bash
set -Eeuo pipefail
command -v node >/dev/null 2>&1 || { echo "SKIP: node not found"; exit 0; }
node -v
node --trace-gc -e '
  const keep = [];
  for (let i = 0; i < 8000; i++) {
    const buf = new Array(256).fill(i);
    if (i % 64 === 0) keep.push(buf);
  }
' 2>&1 | head -n 12
