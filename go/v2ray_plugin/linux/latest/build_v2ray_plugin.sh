#!/usr/bin/env bash
#
# v2ray-plugin（shadowsocks/v2ray-plugin）Linux 构建。
# 1) 在当前 Linux runner 上原生编译 host 架构（不设置 GOOS/GOARCH）。
# 2) 交叉编译 MIPS 小端（mipsle）默认 hardfloat 与 softfloat 两个变体，
#    因为上游 v1.5.0 官方发布资产未提供独立的 linux-mipsle 包。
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

echo "==== 2. Native Linux build (no cross compile) ===="
unset GOOS GOARCH GOARM GOMIPS || true
HOST_OS="$(go env GOOS)"
HOST_ARCH="$(go env GOARCH)"
[ "$HOST_OS" = "linux" ] || { echo "FATAL: expected linux host, got ${HOST_OS}" >&2; exit 1; }
NATIVE_BIN="v2ray-plugin_linux_${HOST_ARCH}"
NATIVE_LOG="$LOG_DIR/go-build-${NATIVE_BIN}.log"
NATIVE_OUT="$ART_DIR/$NATIVE_BIN"
if ! env CGO_ENABLED=0 go build -v \
    -ldflags "-X main.VERSION=${VERSION} -s -w -buildid=" \
    -o "$NATIVE_OUT" >"$NATIVE_LOG" 2>&1; then
  tail -n 120 "$NATIVE_LOG" >&2
  echo "FATAL: native go build failed" >&2
  exit 1
fi
[ -s "$NATIVE_OUT" ] || { echo "FATAL: empty native output" >&2; exit 1; }
native_file="$(file "$NATIVE_OUT")"
echo "file: ${native_file}"
printf '%s\n' "$native_file" | grep -q 'ELF 64-bit LSB' || {
  echo "FATAL: native binary is not an ELF binary" >&2
  exit 1
}
native_meta="$(go version -m "$NATIVE_OUT")"
printf '%s\n' "$native_meta" >"$LOG_DIR/version-linux-${HOST_ARCH}.txt"
printf '%s\n' "$native_meta"
printf '%s\n' "$native_meta" | grep -q 'GOOS=linux' || { echo "FATAL: native GOOS check failed" >&2; exit 1; }
printf '%s\n' "$native_meta" | grep -q "GOARCH=${HOST_ARCH}" || { echo "FATAL: native GOARCH check failed" >&2; exit 1; }
printf '%s\n' "$native_meta" | grep -q 'main.VERSION=v1.5.0' || { echo "FATAL: native VERSION check failed" >&2; exit 1; }
echo "PASS: ${NATIVE_BIN} $(wc -c < "$NATIVE_OUT") bytes"

build_mipsle() {
  local gomips="$1"
  local binary="$2"
  local log="$LOG_DIR/go-build-${binary}.log"
  local out="$ART_DIR/$binary"

  echo "---- cross build ${binary} (GOOS=linux GOARCH=mipsle GOMIPS=${gomips}) ----"
  if ! env CGO_ENABLED=0 GOOS=linux GOARCH=mipsle GOMIPS="$gomips" go build -v \
      -ldflags "-X main.VERSION=${VERSION} -s -w -buildid=" \
      -o "$out" >"$log" 2>&1; then
    tail -n 120 "$log" >&2
    echo "FATAL: go build failed for ${binary}" >&2
    exit 1
  fi
  [ -s "$out" ] || { echo "FATAL: empty output ${binary}" >&2; exit 1; }

  local file_out
  file_out="$(file "$out")"
  echo "file: ${file_out}"
  printf '%s\n' "$file_out" | grep -q 'ELF 32-bit LSB.*MIPS' || {
    echo "FATAL: ${binary} is not a 32-bit little-endian MIPS ELF" >&2
    exit 1
  }

  local meta
  meta="$(go version -m "$out")"
  printf '%s\n' "$meta" >"$LOG_DIR/version-${binary}.txt"
  printf '%s\n' "$meta"
  printf '%s\n' "$meta" | grep -q 'GOOS=linux' || { echo "FATAL: GOOS check failed" >&2; exit 1; }
  printf '%s\n' "$meta" | grep -q 'GOARCH=mipsle' || { echo "FATAL: GOARCH check failed" >&2; exit 1; }
  printf '%s\n' "$meta" | grep -q 'main.VERSION=v1.5.0' || { echo "FATAL: VERSION check failed" >&2; exit 1; }
  echo "PASS: ${binary} $(wc -c < "$out") bytes"
}

echo "==== 3. Cross compile linux/mipsle ===="
build_mipsle hardfloat v2ray-plugin_linux_mipsle
build_mipsle softfloat v2ray-plugin_linux_mipsle_sf

echo "==== 4. Package artifacts ===="
cd "$ART_DIR"
tar -czf "v2ray-plugin-linux-${HOST_ARCH}-${VERSION}.tar.gz" "$NATIVE_BIN"
tar -czf "v2ray-plugin-linux-mipsle-${VERSION}.tar.gz" \
  v2ray-plugin_linux_mipsle v2ray-plugin_linux_mipsle_sf
sha1sum "v2ray-plugin-linux-${HOST_ARCH}-${VERSION}.tar.gz" \
  "v2ray-plugin-linux-mipsle-${VERSION}.tar.gz" \
  "$NATIVE_BIN" v2ray-plugin_linux_mipsle v2ray-plugin_linux_mipsle_sf > SHA1SUMS
{
  echo "project=shadowsocks/v2ray-plugin"
  echo "version=${VERSION}"
  echo "commit=${commit}"
  echo "go=$(go version)"
  echo "native=linux/${HOST_ARCH}"
  echo "cross=linux/mipsle (hardfloat,softfloat)"
} > build-info.txt

ls -la
cat SHA1SUMS
echo "PASS: v2ray-plugin native linux/${HOST_ARCH} and linux/mipsle builds complete"