#!/usr/bin/env bash
set -Eeuo pipefail
command -v node >/dev/null 2>&1 || { echo "SKIP: node not found"; exit 0; }
node -v
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
node --cpu-prof --cpu-prof-dir="$d" -e '
  let s = 0;
  for (let i = 0; i < 2000000; i++) s += (i * 31) ^ (i >>> 3);
  console.log("sum =", s);
'
node -e '
  const fs = require("fs");
  const files = fs.readdirSync(process.argv[1]).filter(f => f.endsWith(".cpuprofile"));
  const p = JSON.parse(fs.readFileSync(process.argv[1] + "/" + files[0], "utf8"));
  console.log("profile:", files[0], "nodes:", p.nodes.length, "samples:", (p.samples || []).length);
' "$d"
