#!/usr/bin/env bash
# MinerU（opendatalab/MinerU）Linux x86_64 Python 源码构建。
# 上游 pyproject.toml 使用 setuptools 构建 `mineru` wheel（版本取自
# mineru/version.py），提供 `mineru` 等 CLI 与 Python 库。构建不下载模型权重；
# 构建 wheel 后在独立 venv 安装全部运行时依赖，验证元数据、库导入、
# `mineru --version` 与 `mineru --help`。
set -euo pipefail

NAME='mineru'
REPO_URL='https://github.com/opendatalab/MinerU.git'
BRANCH='master'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/MinerU"
DIST_DIR="$WORK_DIR/dist"
BUILD_VENV_DIR="$WORK_DIR/build-venv"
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

echo "==== 1. 取源码 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(sed -n 's/^__version__[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' mineru/version.py | head -n 1)"
[ -n "$VERSION" ] || die "无法从 mineru/version.py 解析版本"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 2. 构建 wheel ===="
run build-venv python3 -m venv "$BUILD_VENV_DIR"
run pip-tools "$BUILD_VENV_DIR/bin/python" -m pip install --quiet --upgrade pip "setuptools>=77.0.3" wheel build
run build "$BUILD_VENV_DIR/bin/python" -m build --wheel --no-isolation --outdir "$DIST_DIR" "$SRC_DIR"
WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name '*.whl' | head -n 1)"
[ -n "$WHEEL" ] || die "未生成 wheel"
WHEEL_VERSION="$("$BUILD_VENV_DIR/bin/python" - "$WHEEL" <<'PY'
import email, sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
names = [n for n in z.namelist() if n.endswith('.dist-info/METADATA')]
assert len(names) == 1, names
print(email.message_from_bytes(z.read(names[0]))['Version'])
PY
)"
log "wheel=$(basename "$WHEEL") version=${WHEEL_VERSION}"
[ "$WHEEL_VERSION" = "$VERSION" ] || die "wheel 版本 ${WHEEL_VERSION} 与源码版本 ${VERSION} 不一致"
run wheel-check "$BUILD_VENV_DIR/bin/python" - "$WHEEL" <<'PY'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
names = set(z.namelist())
required = [
    'mineru/__init__.py',
    'mineru/version.py',
    'mineru/types.py',
    'mineru/cli/main.py',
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

import mineru
from mineru.types import Block, PageInfo, TIERS
from mineru.version import __version__ as source_version

expected = sys.argv[1]
installed = version("mineru")
print("version", installed, "expected", expected)
assert installed == expected, (installed, expected)
assert source_version == expected, (source_version, expected)
assert TIERS == ("flash", "basic", "standard", "advanced"), TIERS
assert Block is not None and PageInfo is not None
assert "parse" in dir(mineru)
print("PASS: mineru wheel import + metadata + types API")
PY
run smoke "$RUN_VENV_DIR/bin/python" "$WORK_DIR/smoke.py" "$VERSION"
run cli-version "$RUN_VENV_DIR/bin/mineru" --version
grep -Fq "MinerU version: ${VERSION}" "$LOG_DIR/cli-version.log" || die "mineru --version 输出未包含版本 ${VERSION}"
run cli-help "$RUN_VENV_DIR/bin/mineru" --help
grep -qi 'Usage' "$LOG_DIR/cli-help.log" || die "mineru --help 缺少 Usage"

echo "==== 4. 收集产物 ===="
cp "$WHEEL" "$ART_DIR/"
install -m 0644 LICENSE.md "$ART_DIR/LICENSE.md"
cp "$LOG_DIR/pip_freeze.txt" "$ART_DIR/pip_freeze.txt"

{
    echo "==== python smoke ===="
    cat "$LOG_DIR/smoke.log"
    echo "==== mineru --version ===="
    cat "$LOG_DIR/cli-version.log"
    echo "==== mineru --help (head) ===="
    sed -n '1,50p' "$LOG_DIR/cli-help.log"
    echo "PASS: mineru wheel + CLI smoke verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=opendatalab/MinerU
repo=${REPO_URL}
ref=${BRANCH}
version=${WHEEL_VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python=$(python3 --version 2>&1)
wheel=$(basename "$WHEEL")
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"
cp "$LOG_DIR/build.log" "$ART_DIR/build.log" 2>/dev/null || true

echo "==== 5. 归档校验 ===="
[ -s "$ART_DIR/$(basename "$WHEEL")" ] || die "wheel 为空"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: MinerU 源码编译完成（version=${WHEEL_VERSION} commit=${SHORT_COMMIT}）"
