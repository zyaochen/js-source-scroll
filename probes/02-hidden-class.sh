#!/usr/bin/env bash
set -Eeuo pipefail
command -v node >/dev/null 2>&1 || { echo "SKIP: node not found"; exit 0; }
node -v
node --allow-natives-syntax -e '
  const a = { x: 1, y: 2 };
  const b = { x: 3, y: 4 };
  console.log("HaveSameMap(a, b)      =", %HaveSameMap(a, b));
  console.log("HasFastProperties(a)   =", %HasFastProperties(a));
  delete a.x;
  console.log("after delete x, Fast?  =", %HasFastProperties(a));
'
