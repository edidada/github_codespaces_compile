#!/usr/bin/env bash
# Matrix Synapse（element-hq/synapse）Linux x86_64 源码构建。
# Synapse 是 Matrix 协议的 Python 服务端（homeserver），含 Rust 扩展
#（pyo3 模块 synapse.synapse_rust），通过 maturin 构建 manylinux wheel。
# 动态解析最新稳定 tag（vX.Y.Z），浅克隆源码；Rust 工具链 + Python 3.12
# 执行 `maturin build --release`，随后在独立 venv 中安装 wheel 并冒烟：
# 导入 synapse 与 synapse.synapse_rust、查询版本、运行 synapse_homeserver --help。
# 产物：wheel + BUILD_INFO + SHA256SUMS。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='synapse'
REPO_URL='https://github.com/element-hq/synapse.git'
DEFAULT_BRANCH='develop'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"
WHEEL_DIR="$WORK_DIR/wheels"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$SRC_DIR" "$WHEEL_DIR"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run() {
    local name="$1"; shift
    local logf="$LOG_DIR/${name}.log"
    local start end rc
    start="$(date -u +%s)"
    log "开始 ${name}: $*"
    set +e
    "$@" >"$logf" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "---- ${name} 失败（exit=${rc}），日志末尾 ----" >&2
        tail -n 240 "$logf" >&2 || true
        die "步骤 ${name} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "PASS: ${name}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
python3 --version
rustc --version || true
cargo --version || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
for p in git python3 rustc cargo tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 解析最新稳定版本并克隆源码 ===="
TAG="$(git ls-remote --tags --refs "$REPO_URL" \
    | awk '{print $2}' | sed 's#refs/tags/##' \
    | grep -E '^v?[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)"
if [ -n "${TAG:-}" ]; then REF="$TAG"; else REF="$DEFAULT_BRANCH"; fi
log "解析版本: REF=${REF}"
run clone git clone --depth=1 --branch "$REF" --single-branch "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
VER="${REF#v}"
if [ -z "${TAG:-}" ]; then
    VER="$(sed -n 's/^version = \"\(.*\)\"/\1/p' pyproject.toml | head -n 1)"
fi
[ -n "${VER:-}" ] || VER='unknown'
log "version=${VER} commit=${COMMIT}"

echo "==== 2. 安装 maturin 并构建 wheel ===="
PYTHON_BIN="$(command -v python3)"
VENV_BUILD="$WORK_DIR/build-venv"
run venv python3 -m venv "$VENV_BUILD"
run pip-install "$VENV_BUILD/bin/pip" install --upgrade pip maturin
run maturin-build env PATH="$VENV_BUILD/bin:$PATH" "$VENV_BUILD/bin/maturin" build --release --out "$WHEEL_DIR"
ls -lh "$WHEEL_DIR"
WHL="$(find "$WHEEL_DIR" -maxdepth 1 -type f -name '*.whl' | head -n 1 || true)"
[ -n "${WHL:-}" ] && [ -s "$WHL" ] || die "未生成 wheel"

echo "==== 3. 冒烟校验（独立 venv 安装并导入） ===="
VENV_SMOKE="$WORK_DIR/smoke-venv"
run smoke-venv python3 -m venv "$VENV_SMOKE"
run smoke-install "$VENV_SMOKE/bin/pip" install --no-cache-dir "$WHL"
cd "$WORK_DIR"
run smoke-import "$VENV_SMOKE/bin/python" -c 'import synapse; import synapse.synapse_rust; from synapse.synapse_rust import events; print("synapse", synapse.__version__)'
run smoke-entry "$VENV_SMOKE/bin/synapse_homeserver" --help
grep -qi 'synapse' "$LOG_DIR/smoke-entry.log" || { tail -n 60 "$LOG_DIR/smoke-entry.log" >&2; die "synapse_homeserver --help 输出异常"; }
log "PASS: wheel 安装与入口命令冒烟通过"

echo "==== 4. 打包产物 ===="
cp -a "$WHL" "$ART_DIR/"
cat > "$ART_DIR/BUILD_INFO.txt" <<EOF
name=matrix-synapse
version=${VER}
ref=${REF}
commit=${COMMIT}
python_version=$(python3 --version 2>&1)
rust_version=$(rustc --version 2>&1)
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
wheel=$(basename "$WHL")
EOF
(cd "$ART_DIR" && sha256sum * > SHA256SUMS)
ls -lh "$ART_DIR"
log "PASS: Matrix Synapse 构建打包完成（version=${VER} commit=${COMMIT}）"
