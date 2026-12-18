#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
BUILD_ROOT="$ROOT_DIR/_ucc_build"
ARTIFACT_DIR="$BUILD_ROOT/artifacts"
WORK_DIR="$ROOT_DIR/_work/ucc"
SOURCE_DIR="$WORK_DIR/src"

rm -rf "$BUILD_ROOT" "$WORK_DIR"
mkdir -p "$ARTIFACT_DIR" "$WORK_DIR"

echo "==> cloning https://github.com/nobled/ucc.git"
git clone --depth 1 https://github.com/nobled/ucc.git "$SOURCE_DIR"
cd "$SOURCE_DIR"
COMMIT="$(git rev-parse HEAD)"
echo "==> source commit: $COMMIT"

make -j"$(nproc)"
test -x driver/ucc
test -x ucl/ucl
cp -a driver/ucc "$ARTIFACT_DIR/ucc"
cp -a ucl/ucl "$ARTIFACT_DIR/ucl"
cp -a ucl/assert.o "$ARTIFACT_DIR/assert.o"
cp -a ucl/linux/include "$ARTIFACT_DIR/include"

cat > "$ARTIFACT_DIR/COMMIT.txt" <<EOF
name=ucc
repository=https://github.com/nobled/ucc.git
commit=$COMMIT
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
builder=$(uname -m)
EOF
(cd "$ARTIFACT_DIR" && find . -maxdepth 1 -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt)
echo "==> artifacts:"
ls -lh "$ARTIFACT_DIR"
