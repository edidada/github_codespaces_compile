#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
BUILD_ROOT="$ROOT_DIR/_tinycc_build"
ARTIFACT_DIR="$BUILD_ROOT/artifacts"
WORK_DIR="$ROOT_DIR/_work/tinycc"
SOURCE_DIR="$WORK_DIR/src"

rm -rf "$BUILD_ROOT" "$WORK_DIR"
mkdir -p "$ARTIFACT_DIR" "$WORK_DIR"

echo "==> cloning https://github.com/TinyCC/tinycc.git"
git clone --depth 1 https://github.com/TinyCC/tinycc.git "$SOURCE_DIR"
cd "$SOURCE_DIR"
COMMIT="$(git rev-parse HEAD)"
echo "==> source commit: $COMMIT"

PREFIX="$WORK_DIR/prefix"
./configure --prefix="$PREFIX" --cc=gcc
make -j"$(nproc)"
make install
test -x "$PREFIX/bin/tcc"
tar -C "$PREFIX" -czf "$ARTIFACT_DIR/tinycc-linux-x64.tar.gz" .
cp -a "$PREFIX/bin/tcc" "$ARTIFACT_DIR/tcc"

cat > "$ARTIFACT_DIR/COMMIT.txt" <<EOF
name=tinycc
repository=https://github.com/TinyCC/tinycc.git
commit=$COMMIT
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
builder=$(uname -m)
EOF
(cd "$ARTIFACT_DIR" && find . -maxdepth 1 -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt)
echo "==> artifacts:"
ls -lh "$ARTIFACT_DIR"
