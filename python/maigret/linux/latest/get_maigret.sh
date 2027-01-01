#!/usr/bin/env bash
# Maigret（soxoj/maigret）Linux x86_64 Python 源码构建。
# 上游 pyproject.toml 使用 poetry-core 构建 `maigret` wheel 与 sdist，提供
# `maigret` CLI 与 Python 库。构建流程：
#   1. 克隆 main，从 pyproject.toml 解析版本
#   2. python -m build 产出 wheel + sdist
#   3. 在独立 venv 安装 wheel 及全部运行时依赖，验证元数据/导入/
#      `maigret --version` 与 `maigret --help`
set -euo pipefail

NAME='maigret'
REPO_URL='https://github.com/soxoj/maigret.git'
BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/maigret"
DIST_DIR="$WORK_DIR/dist"
BUILD_VENV_DIR="$WORK_DIR/build-venv"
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
        tail -n 220 "$logf" >&2 || true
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
git --version
for p in git python3 tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 取源码与版本 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(python3 -c "import tomllib; print(tomllib.load(open('pyproject.toml','rb'))['tool']['poetry']['version'])")"
[ -n "$VERSION" ] || die "无法从 pyproject.toml 解析版本"
log "version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 2. 构建 wheel 与 sdist ===="
run build-venv python3 -m venv "$BUILD_VENV_DIR"
run pip-upgrade "$BUILD_VENV_DIR/bin/python" -m pip install --quiet --upgrade pip
run pip-tools "$BUILD_VENV_DIR/bin/python" -m pip install --quiet build poetry-core
run build "$BUILD_VENV_DIR/bin/python" -m build --no-isolation --sdist --wheel --outdir "$DIST_DIR" "$SRC_DIR"
WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name '*.whl' | head -n 1)"
SDIST="$(find "$DIST_DIR" -maxdepth 1 -name '*.tar.gz' | head -n 1)"
[ -n "$WHEEL" ] || die "未生成 wheel"
[ -n "$SDIST" ] || die "未生成 sdist"
WHEEL_VERSION="$("$BUILD_VENV_DIR/bin/python" - "$WHEEL" <<'PY'
import email, sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
names = [n for n in z.namelist() if n.endswith('.dist-info/METADATA')]
assert len(names) == 1, names
print(email.message_from_bytes(z.read(names[0]))['Version'])
PY
)"
log "wheel=$(basename "$WHEEL") sdist=$(basename "$SDIST") version=${WHEEL_VERSION}"
[ "$WHEEL_VERSION" = "$VERSION" ] || die "wheel 版本 ${WHEEL_VERSION} 与源码版本 ${VERSION} 不一致"
run wheel-check "$BUILD_VENV_DIR/bin/python" - "$WHEEL" <<'PY'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
names = set(z.namelist())
required = [
    'maigret/__init__.py',
    'maigret/maigret.py',
    'maigret/__main__.py',
    'maigret/resources/data.json',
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

from maigret.maigret import main

expected = sys.argv[1]
installed = version("maigret")
print("version", installed, "expected", expected)
assert installed == expected, (installed, expected)
assert callable(main)
print("PASS: maigret wheel import + metadata + CLI entry")
PY
run smoke "$RUN_VENV_DIR/bin/python" "$WORK_DIR/smoke.py" "$VERSION"
run cli-version "$RUN_VENV_DIR/bin/maigret" --version
grep -Fq "$VERSION" "$LOG_DIR/cli-version.log" || { cat "$LOG_DIR/cli-version.log" >&2; die "maigret --version 输出未包含版本 ${VERSION}"; }
run cli-help "$RUN_VENV_DIR/bin/maigret" --help
grep -qi 'usage' "$LOG_DIR/cli-help.log" || { cat "$LOG_DIR/cli-help.log" >&2; die "maigret --help 输出缺少 usage"; }

echo "==== 4. 收集产物 ===="
cp "$WHEEL" "$SDIST" "$ART_DIR/"
[ -f LICENSE ] && install -m 0644 LICENSE "$ART_DIR/LICENSE" || true
cp "$LOG_DIR/pip_freeze.txt" "$ART_DIR/pip_freeze.txt"

{
    echo "==== python smoke ===="
    cat "$LOG_DIR/smoke.log"
    echo "==== maigret --version ===="
    cat "$LOG_DIR/cli-version.log"
    echo "==== maigret --help (head) ===="
    sed -n '1,60p' "$LOG_DIR/cli-help.log"
    echo "PASS: maigret wheel + sdist + CLI smoke verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=soxoj/maigret
repo=${REPO_URL}
ref=${BRANCH}
version=${WHEEL_VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python=$(python3 --version 2>&1)
wheel=$(basename "$WHEEL")
sdist=$(basename "$SDIST")
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 5. 归档校验 ===="
[ -s "$ART_DIR/$(basename "$WHEEL")" ] || die "wheel 为空"
[ -s "$ART_DIR/$(basename "$SDIST")" ] || die "sdist 为空"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: Maigret 源码编译完成（version=${WHEEL_VERSION} commit=${SHORT_COMMIT}）"
