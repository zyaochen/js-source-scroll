#!/usr/bin/env bash
set -Eeuo pipefail
command -v node >/dev/null 2>&1 || { echo "SKIP: node not found"; exit 0; }
node -v
run_pool() {
  UV_THREADPOOL_SIZE="$1" node -e '
    const crypto = require("crypto");
    const t0 = performance.now();
    Promise.all([0,1,2,3].map(() => new Promise((res, rej) =>
      crypto.pbkdf2("pw", "salt", 60000, 32, "sha256", (e, k) => e ? rej(e) : res(k))
    ))).then(() => console.log(`UV_THREADPOOL_SIZE=${process.env.UV_THREADPOOL_SIZE}: ${(performance.now()-t0).toFixed(1)} ms`));
  '
}
run_pool 1
run_pool 4
