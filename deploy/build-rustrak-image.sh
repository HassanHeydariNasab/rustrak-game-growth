#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
docker build \
  --build-context rustrak-src=https://github.com/HassanHeydariNasab/rustrak.git#8092f4b67784f92ec9d67cf41bc1de9da4e573af \
  -f "$root/deploy/Dockerfile.rustrak" \
  -t "${1:-rustrak-mcp:0.40.0}" "$root"
