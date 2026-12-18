#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
BUILD_ROOT="$ROOT_DIR/_chibicc_build"
ARTIFACT_DIR="$BUILD_ROOT/artifacts"
WORK_DIR="$ROOT_DIR/_work/chibicc"
SOURCE_DIR="$WORK_DIR/src"

rm -rf "$BUILD_ROOT" "$WORK_DIR"
mkdir -p "$ARTIFACT_DIR" "$WORK_DIR"

echo "==> cloning https://github.com/rui314/chibicc.git"
git clone --depth 1 https://github.com/rui314/chibicc.git "$SOURCE_DIR"
cd "$SOURCE_DIR"
COMMIT="$(git rev-parse HEAD)"
echo "==> source commit: $COMMIT"

make -j"$(nproc)"
test -x chibicc
cp -a chibicc "$ARTIFACT_DIR/chibicc"
# Build the self-hosted stage-2 compiler as an extra artifact.
make -j"$(nproc)" stage2/chibicc
test -x stage2/chibicc
cp -a stage2/chibicc "$ARTIFACT_DIR/chibicc-stage2"
cp -a include "$ARTIFACT_DIR/include"

cat > "$ARTIFACT_DIR/COMMIT.txt" <<EOF
name=chibicc
repository=https://github.com/rui314/chibicc.git
commit=$COMMIT
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
builder=$(uname -m)
EOF
(cd "$ARTIFACT_DIR" && find . -maxdepth 1 -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt)
echo "==> artifacts:"
ls -lh "$ARTIFACT_DIR"
