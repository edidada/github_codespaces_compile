#!/usr/bin/env bash
#
# v2ray-plugin（shadowsocks/v2ray-plugin）macOS 原生编译。
# 在 macOS runner 上不设置 GOOS/GOARCH，直接编译当前宿主架构（arm64）。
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

echo "==== 2. Native macOS build (no cross compile) ===="
unset GOOS GOARCH GOARM GOMIPS || true
HOST_OS="$(go env GOOS)"
HOST_ARCH="$(go env GOARCH)"
[ "$HOST_OS" = "darwin" ] || { echo "FATAL: expected darwin host, got ${HOST_OS}" >&2; exit 1; }

BINARY="v2ray-plugin_darwin_${HOST_ARCH}"
LOG="$LOG_DIR/go-build-${BINARY}.log"
OUT="$ART_DIR/$BINARY"

echo "---- native build darwin/${HOST_ARCH} ----"
if ! env CGO_ENABLED=0 go build -v \
    -ldflags "-X main.VERSION=${VERSION} -s -w -buildid=" \
    -o "$OUT" >"$LOG" 2>&1; then
  tail -n 120 "$LOG" >&2
  echo "FATAL: native go build failed" >&2
  exit 1
fi
[ -s "$OUT" ] || { echo "FATAL: empty output ${BINARY}" >&2; exit 1; }

file_out="$(file "$OUT")"
echo "file: ${file_out}"
printf '%s\n' "$file_out" | grep -q 'Mach-O 64-bit' || {
  echo "FATAL: ${BINARY} is not a 64-bit Mach-O executable" >&2
  exit 1
}

meta="$(go version -m "$OUT")"
printf '%s\n' "$meta" >"$LOG_DIR/version-darwin-${HOST_ARCH}.txt"
printf '%s\n' "$meta"
printf '%s\n' "$meta" | grep -q 'GOOS=darwin' || { echo "FATAL: GOOS check failed" >&2; exit 1; }
printf '%s\n' "$meta" | grep -q "GOARCH=${HOST_ARCH}" || { echo "FATAL: GOARCH check failed" >&2; exit 1; }
printf '%s\n' "$meta" | grep -q 'main.VERSION=v1.5.0' || { echo "FATAL: VERSION check failed" >&2; exit 1; }
echo "PASS: ${BINARY} $(wc -c < "$OUT") bytes"

echo "==== 3. Package artifacts ===="
cd "$ART_DIR"
ARCHIVE="v2ray-plugin-darwin-${HOST_ARCH}-${VERSION}.tar.gz"
tar -czf "$ARCHIVE" "$BINARY"
shasum -a 1 "$ARCHIVE" "$BINARY" > SHA1SUMS
{
  echo "project=shadowsocks/v2ray-plugin"
  echo "version=${VERSION}"
  echo "commit=${commit}"
  echo "go=$(go version)"
  echo "native=darwin/${HOST_ARCH}"
} > build-info.txt

ls -la
cat SHA1SUMS
echo "PASS: v2ray-plugin native darwin/${HOST_ARCH} build complete"