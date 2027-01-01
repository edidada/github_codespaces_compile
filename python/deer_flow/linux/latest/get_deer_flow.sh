#!/usr/bin/env bash
# DeerFlow（bytedance/deer-flow）Linux x86_64 Python 后端源码构建。
# 上游 backend 为 uv workspace（Python 3.12；workspace members:
# packages/harness -> deerflow-harness，packages/extension-api ->
# deerflow-extension-api，均使用 hatchling 构建）。构建流程：
#   1. 克隆 main，读取两个 workspace 包的版本
#   2. uv build 产出 deerflow-harness / deerflow-extension-api 的 wheel + sdist
#   3. 按 backend/uv.lock 建立运行时 venv（仅项目依赖，不装 dev/扩展组），
#      用构建出的 wheel 覆盖安装 workspace 包，校验导入路径位于 site-packages、
#      元数据版本正确，并运行 `deerflow --help` 冒烟
set -euo pipefail

NAME='deer_flow'
REPO_URL='https://github.com/bytedance/deer-flow.git'
BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/deer-flow"
DIST_DIR="$WORK_DIR/dist"
RUN_VENV_DIR="$WORK_DIR/run-venv"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$DIST_DIR"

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
        tail -n 260 "$logf" >&2 || true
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
python3 --version
uv --version
git --version
for p in git python3 uv tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 取源码与版本 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(python3 -c "import tomllib; print(tomllib.load(open('backend/packages/harness/pyproject.toml','rb'))['project']['version'])")"
EXT_VERSION="$(python3 -c "import tomllib; print(tomllib.load(open('backend/packages/extension-api/pyproject.toml','rb'))['project']['version'])")"
[ -n "$VERSION" ] || die "无法从 harness pyproject.toml 解析版本"
[ -n "$EXT_VERSION" ] || die "无法从 extension-api pyproject.toml 解析版本"
log "version=${VERSION} extension_api=${EXT_VERSION} commit=${SHORT_COMMIT}"

echo "==== 2. 构建 workspace wheel 与 sdist ===="
cd "$SRC_DIR/backend"
run build-harness uv build packages/harness --out-dir "$DIST_DIR"
run build-extension-api uv build packages/extension-api --out-dir "$DIST_DIR"
HARNESS_WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name 'deerflow_harness-*.whl' | head -n 1)"
HARNESS_SDIST="$(find "$DIST_DIR" -maxdepth 1 -name 'deerflow_harness-*.tar.gz' | head -n 1)"
EXT_WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name 'deerflow_extension_api-*.whl' | head -n 1)"
EXT_SDIST="$(find "$DIST_DIR" -maxdepth 1 -name 'deerflow_extension_api-*.tar.gz' | head -n 1)"
for f in "$HARNESS_WHEEL" "$HARNESS_SDIST" "$EXT_WHEEL" "$EXT_SDIST"; do
    [ -n "$f" ] && [ -s "$f" ] || die "缺少构建产物（harness/extension-api wheel/sdist）"
done
log "harness_wheel=$(basename "$HARNESS_WHEEL") ext_wheel=$(basename "$EXT_WHEEL")"

echo "==== 3. 建立运行环境并用 wheel 冒烟 ===="
run uv-sync env UV_PROJECT_ENVIRONMENT="$RUN_VENV_DIR" uv sync --locked --no-default-groups
[ -x "$RUN_VENV_DIR/bin/python" ] || die "uv sync 未创建运行 venv"
run install-wheels uv pip install --python "$RUN_VENV_DIR/bin/python" --no-deps --force-reinstall \
    "$HARNESS_WHEEL" "$EXT_WHEEL"
[ -x "$RUN_VENV_DIR/bin/deerflow" ] || die "安装 wheel 后缺少 deerflow 控制台脚本"

cat > "$WORK_DIR/smoke.py" <<'PY'
import importlib.metadata as md
import sys

import deerflow
import deerflow_extension_api

prefix = sys.argv[1]
ext_expected = sys.argv[2]
paths = {}
for mod in (deerflow, deerflow_extension_api):
    path = str(mod.__file__)
    paths[mod.__name__] = path
    print(mod.__name__, path)
    assert "site-packages" in path.replace("\\", "/"), f"not installed from wheel: {path}"

hv = md.version("deerflow-harness")
ev = md.version("deerflow-extension-api")
print("deerflow-harness", hv, "deerflow-extension-api", ev)
assert hv.startswith(prefix), (hv, prefix)
assert ev == ext_expected, (ev, ext_expected)
print("PASS: deerflow wheels import from site-packages + metadata verified")
PY
run smoke "$RUN_VENV_DIR/bin/python" "$WORK_DIR/smoke.py" "${VERSION%%-*}" "$EXT_VERSION"
run cli-help "$RUN_VENV_DIR/bin/deerflow" --help
grep -qi 'usage' "$LOG_DIR/cli-help.log" || { cat "$LOG_DIR/cli-help.log" >&2; die "deerflow --help 输出缺少 usage"; }
uv pip freeze --python "$RUN_VENV_DIR/bin/python" > "$LOG_DIR/pip_freeze.txt" 2>&1 || true

echo "==== 4. 收集产物 ===="
cp "$HARNESS_WHEEL" "$HARNESS_SDIST" "$EXT_WHEEL" "$EXT_SDIST" "$ART_DIR/"
cp "$LOG_DIR/pip_freeze.txt" "$ART_DIR/pip_freeze.txt"

{
    echo "==== python smoke ===="
    cat "$LOG_DIR/smoke.log"
    echo "==== deerflow --help (head) ===="
    sed -n '1,60p' "$LOG_DIR/cli-help.log"
    echo "==== wheel metadata ===="
    echo "harness=$(basename "$HARNESS_WHEEL")"
    echo "extension_api=$(basename "$EXT_WHEEL")"
    echo "PASS: deerflow-harness + deerflow-extension-api wheels + CLI smoke verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=bytedance/deer-flow
component=backend workspace (deerflow-harness, deerflow-extension-api)
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
extension_api_version=${EXT_VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python=$(python3 --version 2>&1)
uv=$(uv --version 2>&1)
harness_wheel=$(basename "$HARNESS_WHEEL")
extension_api_wheel=$(basename "$EXT_WHEEL")
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 5. 归档校验 ===="
for f in "$HARNESS_WHEEL" "$HARNESS_SDIST" "$EXT_WHEEL" "$EXT_SDIST"; do
    [ -s "$ART_DIR/$(basename "$f")" ] || die "产物为空: $(basename "$f")"
done
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: DeerFlow 后端源码编译完成（version=${VERSION} commit=${SHORT_COMMIT}）"
