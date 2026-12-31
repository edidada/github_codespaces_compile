#!/usr/bin/env bash
# RAGFlow（infiniflow/ragflow）Linux x86_64 缩减目标源码构建。
# 上游全量引擎由 Go 服务 + Python 运行时 + Web 前端 + 原生 ORT 库组成，
# 需 Docker/多服务与重型原生依赖；按仓库规范缩小目标，构建其官方发布流程
# 同款 Python SDK 包（sdk/python，`uv build` 产出 ragflow-sdk wheel）。
# 冒烟验证 wheel 元数据、SDK 公开类导入与 RAGFlow 客户端初始化。
set -euo pipefail

NAME='ragflow'
REPO_URL='https://github.com/infiniflow/ragflow.git'
BRANCH='main'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/ragflow"
DIST_DIR="$WORK_DIR/dist"
RUN_VENV_DIR="$WORK_DIR/run-venv"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$DIST_DIR"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run() {
    local step="$1"; shift
    local logf="$LOG_DIR/${step}.log"
    local start end rc
    start="$(date -u +%s)"
    log "开始 ${step} ..."
    set +e
    "$@" >"$logf" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "---- ${step} 失败（exit=${rc}），日志末尾 ----" >&2
        tail -n 220 "$logf" >&2 || true
        die "步骤 ${step} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "PASS: ${step}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
python3 --version
command -v uv >/dev/null || die "缺少 uv"
uv --version

echo "==== 1. 取源码 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
[ -f sdk/python/pyproject.toml ] || die "缺少 sdk/python/pyproject.toml"
VERSION="$(python3 - <<'PY'
import tomllib
with open('sdk/python/pyproject.toml', 'rb') as f:
    print(tomllib.load(f)['project']['version'])
PY
)"
[ -n "$VERSION" ] || die "无法解析 ragflow-sdk 版本"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 2. 构建 ragflow-sdk wheel ===="
(
    cd "$SRC_DIR/sdk/python"
    uv build --wheel --out-dir "$DIST_DIR"
) >"$LOG_DIR/build.log" 2>&1 || {
    echo "---- build 失败，日志末尾 ----" >&2
    tail -n 220 "$LOG_DIR/build.log" >&2 || true
    die "uv build --wheel 失败"
}
log "PASS: build（ragflow-sdk wheel）"
WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name '*.whl' | head -n 1)"
[ -n "$WHEEL" ] || die "未生成 wheel"
WHEEL_VERSION="$(python3 - "$WHEEL" <<'PY'
import email, sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
names = [n for n in z.namelist() if n.endswith('.dist-info/METADATA')]
assert len(names) == 1, names
print(email.message_from_bytes(z.read(names[0]))['Version'])
PY
)"
log "wheel=$(basename "$WHEEL") version=${WHEEL_VERSION}"
[ "$WHEEL_VERSION" = "$VERSION" ] || die "wheel 版本 ${WHEEL_VERSION} 与 pyproject 版本 ${VERSION} 不一致"
python3 - "$WHEEL" <<'PY'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
names = set(z.namelist())
required = [
    'ragflow_sdk/__init__.py',
    'ragflow_sdk/ragflow.py',
    'ragflow_sdk/modules/dataset.py',
    'ragflow_sdk/modules/chat.py',
]
missing = [p for p in required if p not in names]
assert not missing, f'missing wheel files: {missing}'
print('wheel files:', len(names), 'required modules ok')
PY

echo "==== 3. 安装并冒烟测试 ===="
run run-venv python3 -m venv "$RUN_VENV_DIR"
run pip-install "$RUN_VENV_DIR/bin/python" -m pip install --quiet "$WHEEL"
"$RUN_VENV_DIR/bin/python" -m pip freeze > "$LOG_DIR/pip_freeze.txt" 2>&1 || true

cat > "$WORK_DIR/smoke.py" <<'PY'
import sys
from importlib.metadata import version

import ragflow_sdk
from ragflow_sdk import RAGFlow, DataSet, Chat, Document, Chunk, Agent, Memory, Session

expected = sys.argv[1]
installed = version("ragflow-sdk")
print("version", installed, "expected", expected)
assert installed == expected, (installed, expected)
assert ragflow_sdk.__version__ == expected, (ragflow_sdk.__version__, expected)
for cls in (RAGFlow, DataSet, Chat, Document, Chunk, Agent, Memory, Session):
    assert cls is not None
client = RAGFlow(api_key="smoke-key", base_url="http://127.0.0.1:9380")
assert client.api_url == "http://127.0.0.1:9380/api/v1", client.api_url
assert callable(client.create_dataset)
print("PASS: ragflow-sdk wheel import + metadata + client init")
PY
run smoke "$RUN_VENV_DIR/bin/python" "$WORK_DIR/smoke.py" "$VERSION"

echo "==== 4. 收集产物 ===="
cp "$WHEEL" "$ART_DIR/"
git archive --format=tar.gz --prefix="${NAME}-sdk-${VERSION}/" -o "$ART_DIR/${NAME}-sdk-${VERSION}-source.tar.gz" HEAD sdk/python
install -m 0644 LICENSE "$ART_DIR/LICENSE"
cp "$LOG_DIR/pip_freeze.txt" "$ART_DIR/pip_freeze.txt"
{
    echo "==== python smoke ===="
    cat "$LOG_DIR/smoke.log"
    echo "PASS: ragflow-sdk wheel smoke verified"
} > "$ART_DIR/${NAME}-smoke.log"
cp "$LOG_DIR/build.log" "$ART_DIR/build.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=infiniflow/ragflow
target=python-sdk (sdk/python)
repo=${REPO_URL}
ref=${BRANCH}
version=${WHEEL_VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python=$(python3 --version 2>&1)
uv=$(uv --version 2>&1)
wheel=$(basename "$WHEEL")
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 5. 归档校验 ===="
[ -s "$ART_DIR/$(basename "$WHEEL")" ] || die "wheel 为空"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: RAGFlow SDK 源码编译完成（version=${WHEEL_VERSION} commit=${SHORT_COMMIT}）"
