#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
WORK_DIR="$ROOT/_wine_build"
SRC_DIR="$WORK_DIR/src"
BUILD_DIR="$WORK_DIR/build"
PREFIX="$WORK_DIR/prefix"
ART_DIR="$WORK_DIR/artifacts"

rm -rf "$WORK_DIR"
mkdir -p "$ART_DIR" "$BUILD_DIR"

echo "== host =="
uname -a
echo "cpus=$(nproc)"
free -h
df -h /

echo "== resolve latest Wine stable release tag =="
WINE_TAG="$(git ls-remote --tags --refs https://github.com/wine-mirror/wine.git \
  | sed 's#.*refs/tags/##' \
  | grep -E '^wine-[0-9]+\.0$' \
  | sort -V | tail -1)"
if [ -z "$WINE_TAG" ]; then
  echo "failed to resolve Wine tag"
  exit 1
fi
echo "WINE_TAG=${WINE_TAG}"

echo "== install build dependencies =="
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  ca-certificates git file xz-utils \
  build-essential gcc g++ make pkg-config autoconf automake libtool flex bison gettext \
  gcc-mingw-w64-x86-64 \
  libfreetype-dev libfontconfig-dev \
  libx11-dev libxext-dev libxrandr-dev libxrender-dev libxfixes-dev \
  libxcursor-dev libxi-dev libxinerama-dev libxcomposite-dev libxshmfence-dev \
  libxkbcommon-dev libwayland-dev libvulkan-dev libgl1-mesa-dev \
  libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev \
  libpulse-dev libasound2-dev libudev-dev libunwind-dev \
  libxml2-dev libssl-dev libkrb5-dev libgnutls28-dev libdbus-1-dev libncurses-dev

echo "== clone Wine =="
git clone --depth 1 --branch "$WINE_TAG" https://github.com/wine-mirror/wine.git "$SRC_DIR"
cd "$SRC_DIR"
echo "wine commit: $(git rev-parse HEAD)"

echo "== configure Wine (x86_64 only) =="
cd "$BUILD_DIR"
x86_64_CC=x86_64-w64-mingw32-gcc "$SRC_DIR/configure" \
  --prefix="$PREFIX" \
  --enable-archs=x86_64 \
  --disable-tests \
  --disable-werror

echo "== build Wine =="
make -j"$(nproc)"

echo "== install Wine =="
make install

echo "== verify Wine =="
WINE_BIN=""
if [ -x "$PREFIX/bin/wine" ]; then
  WINE_BIN="$PREFIX/bin/wine"
elif [ -x "$PREFIX/bin/wine64" ]; then
  WINE_BIN="$PREFIX/bin/wine64"
else
  echo "wine binary not found under $PREFIX/bin"
  ls -la "$PREFIX/bin" || true
  exit 1
fi
"$WINE_BIN" --version | tee "$ART_DIR/WINE_VERSION.txt"

echo "== collect artifacts =="
tar -czf "$ART_DIR/wine-${WINE_TAG}-linux-x64.tar.gz" -C "$PREFIX" .
echo "wine ${WINE_TAG} $(git -C "$SRC_DIR" rev-parse HEAD)" > "$ART_DIR/COMMIT.txt"
(
  cd "$ART_DIR"
  find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt
)
ls -lh "$ART_DIR"
echo "== done =="