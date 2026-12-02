#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
context=$(mktemp -d)
trap 'python3 - "$context" <<\PY
import shutil
import sys
shutil.rmtree(sys.argv[1])
PY' EXIT

cargo build --manifest-path "$root/postgres/Cargo.toml" --release --locked
install -m 0755 "$root/postgres/target/release/game-growth-postgres" "$context/game-growth-postgres"
docker build -f "$root/postgres/Dockerfile.runtime" -t "${1:-game-growth-postgres:0.4.14}" "$context"
