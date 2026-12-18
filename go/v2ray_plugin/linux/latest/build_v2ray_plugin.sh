#!/usr/bin/env bash
#
# v2ray-plugin（shadowsocks/v2ray-plugin）Linux MIPS little-endian 交叉编译。
# 上游 v1.5.0 的官方发布资产未提供独立的 linux-mipsle 包，因此从源码编译。
# 同时构建默认 hardfloat 与 softfloat 两个变体，适配 MIPS 小端 OpenWrt 路由器。
set -euo pipefail

WORK_DIR="$(pwd)/_v2ray_plugin_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/v2ray-plugin"
VERSION="v1.5.0"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

echo "==== 0. Host environment ===="
uname -a
command -v go >/dev/null 2>&1 || { echo "FATAL: go not found" >&2; exit 127; }
go version

echo "==== 1. Fetch source ${VERSION} ===="
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$VERSION" \
  https://github.com/shadowsocks/v2ray-plugin.git "$SRC_DIR"
cd "$SRC_DIR"
commit="$(git rev-parse --short HEAD)"
tag="$(git describe --tags --exact-match)"
echo "PASS: source ready commit=${commit} tag=${tag}"

build_and_check() {
  local goarch="$1"
  local gomips="$2"
  local binary="$3"
  local log="$LOG_DIR/go-build-${binary}.log"
  local out="$ART_DIR/$binary"

  echo "---- build ${binary} (GOARCH=${goarch} GOMIPS=${gomips}) ----"
  if ! env CGO_ENABLED=0 GOOS=linux GOARCH="$goarch" GOMIPS="$gomips" go build -v \
      -ldflags "-X main.VERSION=${VERSION} -s -w -buildid=" \
      -o "$out" >"$log" 2>&1; then
    tail -n 120 "$log" >&2
    echo "FATAL: go build failed for ${binary}" >&2
    exit 1
  fi
  [ -s "$out" ] || { echo "FATAL: empty output ${binary}" >&2; exit 1; }

  file_out="$(file "$out")"
  echo "file: ${file_out}"
  printf '%s\n' "$file_out" | grep -q 'ELF 32-bit LSB.*MIPS' || {
    echo "FATAL: ${binary} is not a 32-bit little-endian MIPS ELF" >&2
    exit 1
  }

  local meta
  meta="$(go version -m "$out")"
  printf '%s\n' "$meta" >"$LOG_DIR/version-mipsle.txt"
  printf '%s\n' "$meta"
  printf '%s\n' "$meta" | grep -q 'GOOS=linux' || { echo "FATAL: GOOS check failed" >&2; exit 1; }
  printf '%s\n' "$meta" | grep -q "GOARCH=${goarch}" || { echo "FATAL: GOARCH check failed" >&2; exit 1; }
  printf '%s\n' "$meta" | grep -q 'main.VERSION=v1.5.0' || { echo "FATAL: VERSION check failed" >&2; exit 1; }
  echo "PASS: ${binary} $(wc -c < "$out") bytes"
}

echo "==== 2. Cross compile linux/mipsle ===="
build_and_check mipsle hardfloat v2ray-plugin_linux_mipsle
build_and_check mipsle softfloat v2ray-plugin_linux_mipsle_sf

echo "==== 3. Package artifacts ===="
cd "$ART_DIR"
tar -czf "v2ray-plugin-linux-mipsle-${VERSION}.tar.gz" \
  v2ray-plugin_linux_mipsle v2ray-plugin_linux_mipsle_sf
sha1sum v2ray-plugin-linux-mipsle-${VERSION}.tar.gz \
  v2ray-plugin_linux_mipsle v2ray-plugin_linux_mipsle_sf > SHA1SUMS
{
  echo "project=shadowsocks/v2ray-plugin"
  echo "version=${VERSION}"
  echo "commit=${commit}"
  echo "go=$(go version)"
  echo "target=linux/mipsle"
  echo "variants=hardfloat,softfloat"
} > build-info.txt

ls -la
cat SHA1SUMS
echo "PASS: v2ray-plugin linux/mipsle build and packaging complete"