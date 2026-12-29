#!/usr/bin/env bash
# Tree-sitter（tree-sitter/tree-sitter）Linux x86_64 源码编译。
# 构建两个官方入口：
#   1) C 运行时库：Makefile 生成 libtree-sitter.a / libtree-sitter.so / tree-sitter.pc / api.h
#   2) Rust CLI：cargo build --release --locked -p tree-sitter-cli，生成 target/release/tree-sitter
# 冒烟：C 程序静态链接 libtree-sitter.a 并创建/销毁 TSParser；CLI 执行 --version / init-config。
set -euo pipefail

NAME='tree_sitter'
REPO_URL='https://github.com/tree-sitter/tree-sitter.git'
BRANCH='master'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/tree-sitter"
DIST_DIR="$WORK_DIR/dist"
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$DIST_DIR"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run() {
  local name="$1"; shift
  local logf="$LOG_DIR/${name}.log"
  local start end rc
  start="$(date -u +%s)"
  log "开始 ${name} ..."
  set +e
  "$@" >"$logf" 2>&1
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    echo "---- ${name} 输出末尾（exit=${rc}）----" >&2
    tail -n 250 "$logf" >&2 || true
    die "步骤 ${name} 失败（exit=${rc}）"
  fi
  end="$(date -u +%s)"
  log "PASS: ${name}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
rustc --version
cargo --version
cc --version | sed -n '1p'
make --version | sed -n '1p'

echo "==== 1. 安装基础构建依赖 ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends \
  build-essential pkg-config ca-certificates

echo "==== 2. 取源码 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -n 1)"
[ -n "$VERSION" ] || die "无法从 Cargo.toml 解析版本"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. 编译 C 运行时库（Makefile） ===="
run make-lib make -j"$(nproc)"
test -f libtree-sitter.a || die "未生成 libtree-sitter.a"
test -f libtree-sitter.so || die "未生成 libtree-sitter.so"
test -f tree-sitter.pc || die "未生成 tree-sitter.pc"
ls -lh libtree-sitter.a libtree-sitter.so tree-sitter.pc

echo "==== 4. 编译 Rust CLI ===="
run cargo-build cargo build --release --locked -p tree-sitter-cli
CLI="$SRC_DIR/target/release/tree-sitter"
test -x "$CLI" || die "未生成 tree-sitter CLI"
"$CLI" --version | tee "$LOG_DIR/cli-version.txt"
grep -q "$VERSION" "$LOG_DIR/cli-version.txt" || die "CLI 版本与 Cargo.toml 不一致"

echo "==== 5. 冒烟测试（C 静态库 + CLI） ===="
mkdir -p "$WORK_DIR/smoke-home"
cat > "$WORK_DIR/smoke.c" <<'EOF'
#include <stdio.h>
#include <tree_sitter/api.h>

int main(void) {
  TSParser *parser = ts_parser_new();
  if (!parser) {
    fprintf(stderr, "ts_parser_new failed\n");
    return 1;
  }
  ts_parser_delete(parser);
  printf("tree_sitter_language_version=%d\n", TREE_SITTER_LANGUAGE_VERSION);
  return TREE_SITTER_LANGUAGE_VERSION == 15 ? 0 : 2;
}
EOF
run smoke-compile cc -std=c11 -Wall -Wextra -Ilib/include "$WORK_DIR/smoke.c" \
  libtree-sitter.a -o "$WORK_DIR/smoke"
run smoke-run "$WORK_DIR/smoke"
run cli-smoke bash -c "HOME='$WORK_DIR/smoke-home' XDG_CONFIG_HOME='$WORK_DIR/smoke-home/.config' '$CLI' init-config && find '$WORK_DIR/smoke-home' -name config.json -type f | grep -q ."
log "PASS: C 运行时库与 CLI 冒烟通过"

echo "==== 6. 收集产物 ===="
install -m 0755 "$CLI" "$ART_DIR/tree-sitter"
install -m 0644 libtree-sitter.a "$ART_DIR/libtree-sitter.a"
install -m 0755 libtree-sitter.so "$ART_DIR/libtree-sitter.so"
install -m 0644 tree-sitter.pc "$ART_DIR/tree-sitter.pc"
mkdir -p "$ART_DIR/include/tree_sitter"
install -m 0644 lib/include/tree_sitter/api.h "$ART_DIR/include/tree_sitter/api.h"
install -m 0644 LICENSE "$ART_DIR/LICENSE"
cat > "$ART_DIR/VERSION.txt" <<EOF
project=tree-sitter/tree-sitter
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
commit=${COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
c_library=libtree-sitter.a,libtree-sitter.so,tree-sitter.pc,include/tree_sitter/api.h
cli=tree-sitter
EOF
cp "$LOG_DIR/cli-version.txt" "$ART_DIR/cli-version.txt"

echo "==== 7. 归档校验 ===="
[ -n "$(ls -A "$ART_DIR" 2>/dev/null)" ] || die "产物目录为空"
( cd "$ART_DIR" && find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
echo "---- 产物清单 ----"
ls -lhR "$ART_DIR" | sed 's/^/  /'
echo "PASS: tree-sitter 源码编译完成（version=${VERSION} commit=${SHORT_COMMIT}）"
