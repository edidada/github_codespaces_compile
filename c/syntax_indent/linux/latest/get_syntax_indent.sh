#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
BUILD_ROOT="$ROOT_DIR/_syntax_indent_build"
ARTIFACT_DIR="$BUILD_ROOT/artifacts"
WORK_DIR="$ROOT_DIR/_work/syntax_indent"
SOURCE_DIR="$WORK_DIR/src"

rm -rf "$BUILD_ROOT" "$WORK_DIR"
mkdir -p "$ARTIFACT_DIR" "$WORK_DIR"

echo "==> cloning https://github.com/dingfen/syntax_indent.git"
git clone --depth 1 https://github.com/dingfen/syntax_indent.git "$SOURCE_DIR"
cd "$SOURCE_DIR"
COMMIT="$(git rev-parse HEAD)"
echo "==> source commit: $COMMIT"

# The upstream Makefile runs `mkdir build`, but a tracked build/ directory exists.
rm -rf build
make TARGET CFLAGS="-I include/ -fcommon"
test -x build/lex
test -x build/syntax
cp -a build/lex build/syntax "$ARTIFACT_DIR/"

cat > "$ARTIFACT_DIR/COMMIT.txt" <<EOF
name=syntax_indent
repository=https://github.com/dingfen/syntax_indent.git
commit=$COMMIT
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
builder=$(uname -m)
EOF
(cd "$ARTIFACT_DIR" && find . -maxdepth 1 -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt)
echo "==> artifacts:"
ls -lh "$ARTIFACT_DIR"
