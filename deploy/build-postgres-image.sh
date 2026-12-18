#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
docker build -f "$root/postgres/Dockerfile" -t "${1:-game-growth-postgres:0.7.0}" "$root"
