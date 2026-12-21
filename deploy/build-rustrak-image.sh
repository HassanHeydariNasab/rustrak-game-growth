#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
docker build \
  --build-context rustrak-src=https://github.com/rustrak/rustrak.git#main \
  -f "$root/deploy/Dockerfile.rustrak" \
  -t "${1:-rustrak-upstream:main}" "$root"
