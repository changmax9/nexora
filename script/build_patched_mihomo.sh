#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
commit=0455d0d28c4526937380505153e65a843d8612e8
mkdir -p "$root/core"
stage="$(mktemp -d "$root/core/.secure-build.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

git clone --quiet --depth=1 --branch v1.19.34 https://github.com/MetaCubeX/mihomo.git "$stage/source"
cd "$stage/source"
[[ "$(git rev-parse HEAD)" == "$commit" ]]
git apply "$root/script/patches/mihomo-v1.19.34-security.patch"
export GOTOOLCHAIN=go1.27.5 CGO_ENABLED=0 GOWORK=off
go mod verify
go build -mod=readonly -buildvcs=false -trimpath -tags with_gvisor \
  -ldflags '-s -w -buildid= -X github.com/metacubex/mihomo/constant.Version=v1.19.34-nexora.1' \
  -o "$stage/mihomo" .
"$stage/mihomo" -v
mv "$stage/mihomo" "$root/core/mihomo"
