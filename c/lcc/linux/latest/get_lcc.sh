#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
BUILD_ROOT="$ROOT_DIR/_lcc_build"
ARTIFACT_DIR="$BUILD_ROOT/artifacts"
WORK_DIR="$ROOT_DIR/_work/lcc"
SOURCE_DIR="$WORK_DIR/src"

rm -rf "$BUILD_ROOT" "$WORK_DIR"
mkdir -p "$ARTIFACT_DIR" "$WORK_DIR"

echo "==> cloning https://github.com/drh/lcc.git"
git clone --depth 1 https://github.com/drh/lcc.git "$SOURCE_DIR"
cd "$SOURCE_DIR"
COMMIT="$(git rev-parse HEAD)"
echo "==> source commit: $COMMIT"

BUILD_DIR="$WORK_DIR/build"
mkdir -p "$BUILD_DIR"
make -j"$(nproc)" BUILDDIR="$BUILD_DIR" HOSTFILE=etc/linux.c CC=gcc \
  CFLAGS='-g -O2 -std=gnu89 -fcommon -Wno-implicit-function-declaration -Wno-implicit-int -Wno-int-conversion -Wno-incompatible-pointer-types -Wno-error=implicit-function-declaration -Wno-error=implicit-int -Wno-error=int-conversion -Wno-error=incompatible-pointer-types' \
  all
for f in rcc lburg cpp lcc bprint; do test -x "$BUILD_DIR/$f"; cp -a "$BUILD_DIR/$f" "$ARTIFACT_DIR/$f"; done
test -f "$BUILD_DIR/liblcc.a"
cp -a "$BUILD_DIR/liblcc.a" "$ARTIFACT_DIR/liblcc.a"
mkdir -p "$ARTIFACT_DIR/include"
cp -a include/x86/linux/. "$ARTIFACT_DIR/include/"

cat > "$ARTIFACT_DIR/COMMIT.txt" <<EOF
name=lcc
repository=https://github.com/drh/lcc.git
commit=$COMMIT
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
builder=$(uname -m)
EOF
(cd "$ARTIFACT_DIR" && find . -maxdepth 1 -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt)
echo "==> artifacts:"
ls -lh "$ARTIFACT_DIR"
