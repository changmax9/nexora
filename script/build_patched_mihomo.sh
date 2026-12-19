#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
commit=af0c8cd6fe314e01cad8bb6bfbe3df717262a1a0
mkdir -p "$root/core"
stage="$(mktemp -d "$root/core/.secure-build.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

git clone --quiet --depth=1 --branch v1.19.35 https://github.com/MetaCubeX/mihomo.git "$stage/source"
cd "$stage/source"
[[ "$(git rev-parse HEAD)" == "$commit" ]]
git apply "$root/script/patches/mihomo-v1.19.35-security.patch"
export GOTOOLCHAIN=go1.27.5 CGO_ENABLED=0 GOWORK=off
go mod verify
go build -mod=readonly -buildvcs=false -trimpath -tags with_gvisor \
  -ldflags '-s -w -buildid= -X github.com/metacubex/mihomo/constant.Version=v1.19.35-nexora.1' \
  -o "$stage/mihomo" .
"$stage/mihomo" -v
mv "$stage/mihomo" "$root/core/mihomo"
