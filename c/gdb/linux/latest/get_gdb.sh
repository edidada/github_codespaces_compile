#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
WORK_DIR="$ROOT/_gdb_build"
SRC_DIR="$WORK_DIR/src"
BUILD_DIR="$WORK_DIR/build"
PREFIX="$WORK_DIR/prefix"
ART_DIR="$WORK_DIR/artifacts"

rm -rf "$WORK_DIR"
mkdir -p "$ART_DIR" "$BUILD_DIR" "$PREFIX"

echo "== host =="
uname -a
echo "cpus=$(nproc)"
free -h
df -h /

echo "== resolve latest GDB stable release tag =="
GDB_TAG="$(git ls-remote --tags --refs https://sourceware.org/git/binutils-gdb.git \
  | sed 's#.*refs/tags/##' \
  | grep -E '^gdb-[0-9]+\.[0-9]+-release$' \
  | sort -V | tail -1)"
if [ -z "$GDB_TAG" ]; then
  echo "failed to resolve GDB tag"
  exit 1
fi
echo "GDB_TAG=${GDB_TAG}"

echo "== install build dependencies =="
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  ca-certificates git file xz-utils \
  build-essential make gcc g++ pkg-config gettext \
  texinfo bison flex \
  libgmp-dev libmpfr-dev libmpc-dev libisl-dev \
  libreadline-dev libncurses-dev zlib1g-dev libexpat1-dev libzstd-dev \
  python3

echo "== clone binutils-gdb =="
git clone --depth 1 --branch "$GDB_TAG" https://sourceware.org/git/binutils-gdb.git "$SRC_DIR"
cd "$SRC_DIR"
echo "gdb commit: $(git rev-parse HEAD)"

echo "== configure GDB =="
cd "$BUILD_DIR"
"$SRC_DIR/configure" \
  --prefix="$PREFIX" \
  --disable-werror \
  --disable-nls \
  --disable-sim \
  --with-python=no

echo "== build GDB =="
make -j"$(nproc)" all-gdb

echo "== verify GDB =="
if [ ! -x "$BUILD_DIR/gdb/gdb" ]; then
  echo "gdb binary not found"
  exit 1
fi
"$BUILD_DIR/gdb/gdb" --version | head -1 | tee "$ART_DIR/GDB_VERSION.txt"

echo "== collect artifacts =="
strip --strip-debug "$BUILD_DIR/gdb/gdb"
cp -p "$BUILD_DIR/gdb/gdb" "$ART_DIR/gdb"
file "$ART_DIR/gdb"
if ! file "$ART_DIR/gdb" | grep -q 'ELF 64-bit.*x86-64'; then
  echo "unexpected binary format"
  exit 1
fi
tar -czf "$ART_DIR/gdb-${GDB_TAG}-linux-x64.tar.gz" -C "$ART_DIR" gdb
echo "gdb ${GDB_TAG} $(git -C "$SRC_DIR" rev-parse HEAD)" > "$ART_DIR/COMMIT.txt"
(
  cd "$ART_DIR"
  find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt
)
ls -lh "$ART_DIR"
echo "== done =="