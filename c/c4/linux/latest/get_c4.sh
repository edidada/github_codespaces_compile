#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
BUILD_ROOT="$ROOT_DIR/_c4_build"
ARTIFACT_DIR="$BUILD_ROOT/artifacts"
WORK_DIR="$ROOT_DIR/_work/c4"
SOURCE_DIR="$WORK_DIR/src"

rm -rf "$BUILD_ROOT" "$WORK_DIR"
mkdir -p "$ARTIFACT_DIR" "$WORK_DIR"

echo "==> cloning https://github.com/rswier/c4.git"
git clone --depth 1 https://github.com/rswier/c4.git "$SOURCE_DIR"
cd "$SOURCE_DIR"
COMMIT="$(git rev-parse HEAD)"
echo "==> source commit: $COMMIT"

gcc -O2 -o c4 c4.c
test -x c4
./c4 hello.c > "$BUILD_ROOT/smoke.log" 2>&1 || true
cp -a c4 "$ARTIFACT_DIR/c4"
cp -a hello.c "$ARTIFACT_DIR/hello.c"

cat > "$ARTIFACT_DIR/COMMIT.txt" <<EOF
name=c4
repository=https://github.com/rswier/c4.git
commit=$COMMIT
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
builder=$(uname -m)
EOF
(cd "$ARTIFACT_DIR" && find . -maxdepth 1 -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt)
echo "==> artifacts:"
ls -lh "$ARTIFACT_DIR"
