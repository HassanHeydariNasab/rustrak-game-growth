#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

upstream="$work/upstream"
context="$work/image"
git clone --quiet --depth 1 --branch v0.39.1 https://github.com/rustrak/rustrak.git "$upstream"
git -C "$upstream" apply "$root/deploy/rustrak-plugin-tools.patch"

cd "$upstream"
pnpm install --frozen-lockfile
pnpm turbo run build --filter=@rustrak/dashboard
bash scripts/bundle-dashboard.sh

mkdir -p "$context/deploy" "$context/postgres"
cp -r apps/server "$context/deploy/rustrak"
cp -r apps/server/.cargo "$context/"
cp -r "$root/deploy/distribution" "$context/deploy/"
cp -r "$root/queries" "$context/"
cp -r "$root/postgres/Cargo.toml" "$root/postgres/src" "$root/postgres/logs-schema.sql" "$context/postgres/"

docker build -f "$context/deploy/distribution/Dockerfile" -t "${1:-rustrak-game-growth:0.39.1}" "$context"
