#!/usr/bin/env bash
# VoxCPM（OpenBMB/VoxCPM）Linux x86_64 Python 源码构建。
# 上游 pyproject.toml 使用 setuptools + setuptools_scm 动态版本，产物为 voxcpm wheel，
# 提供 `voxcpm` CLI 与 `voxcpm` Python 库。构建不下载任何模型权重；
# 冒烟在独立 venv 安装 wheel（PyTorch CPU 轮子 + 导入所需最小依赖），验证 wheel
# 元数据、`import voxcpm`、timestamps API 与 `voxcpm --help`。
set -euo pipefail

NAME='voxcpm'
REPO_URL='https://github.com/OpenBMB/VoxCPM.git'
BRANCH='main'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/VoxCPM"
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

echo "==== 1. 取源码与版本 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
if git fetch --quiet --depth=1 origin "+refs/tags/*:refs/tags/*" >"$LOG_DIR/fetch-tags.log" 2>&1; then
    log "tags fetched"
else
    log "WARN: 抓取 tags 失败，使用 0.0.0 作为构建版本"
fi
TAG="$(git tag --list 2>/dev/null | sort -V | tail -n 1 || true)"
[ -n "$TAG" ] || TAG='0.0.0'
VERSION="$TAG"
export SETUPTOOLS_SCM_PRETEND_VERSION="$VERSION"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 2. 构建 wheel ===="
run build-venv python3 -m venv "$BUILD_VENV_DIR"
run pip-tools "$BUILD_VENV_DIR/bin/python" -m pip install --quiet --upgrade pip "setuptools>=64" wheel build "setuptools-scm>=8"
run build env SETUPTOOLS_SCM_PRETEND_VERSION="$VERSION" "$BUILD_VENV_DIR/bin/python" -m build --wheel --no-isolation --outdir "$DIST_DIR" "$SRC_DIR"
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
run wheel-check "$BUILD_VENV_DIR/bin/python" - "$WHEEL" <<'PY'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
names = set(z.namelist())
required = [
    'voxcpm/__init__.py',
    'voxcpm/cli.py',
    'voxcpm/core.py',
    'voxcpm/model/voxcpm2.py',
    'voxcpm/timestamps/__init__.py',
]
missing = [p for p in required if p not in names]
assert not missing, f'missing wheel files: {missing}'
print('wheel files:', len(names), 'required modules ok')
PY

echo "==== 3. 安装并冒烟测试 ===="
run run-venv python3 -m venv "$RUN_VENV_DIR"
run pip-base "$RUN_VENV_DIR/bin/python" -m pip install --quiet --upgrade pip
run pip-torch "$RUN_VENV_DIR/bin/python" -m pip install --quiet --index-url https://download.pytorch.org/whl/cpu "torch==2.6.0" "torchaudio==2.6.0"
run pip-wheel "$RUN_VENV_DIR/bin/python" -m pip install --quiet --no-deps "$WHEEL"
run pip-deps "$RUN_VENV_DIR/bin/python" -m pip install --quiet numpy huggingface_hub einops pydantic tqdm transformers safetensors librosa
"$RUN_VENV_DIR/bin/python" -m pip freeze > "$LOG_DIR/pip_freeze.txt" 2>&1 || true

cat > "$WORK_DIR/smoke.py" <<'PY'
import sys
from importlib.metadata import version

import voxcpm
from voxcpm import VoxCPM, resolve_model_path
from voxcpm.timestamps import TimestampItem

expected = sys.argv[1]
installed = version("voxcpm")
print("version", installed, "expected", expected)
assert installed == expected, (installed, expected)
assert VoxCPM is not None and callable(resolve_model_path)
item = TimestampItem(text="hello", start=0.0, end=1.25, level="word")
assert item.to_dict() == {"text": "hello", "start": 0.0, "end": 1.25, "level": "word"}
print("PASS: voxcpm wheel import + metadata + timestamps API")
PY
run smoke "$RUN_VENV_DIR/bin/python" "$WORK_DIR/smoke.py" "$WHEEL_VERSION"
run cli-help "$RUN_VENV_DIR/bin/voxcpm" --help
grep -qi 'usage' "$LOG_DIR/cli-help.log" || die "voxcpm --help 缺少 usage"

echo "==== 4. 收集产物 ===="
cp "$WHEEL" "$ART_DIR/"
git archive --format=tar.gz --prefix="${NAME}-${VERSION}/" -o "$ART_DIR/${NAME}-${VERSION}-source.tar.gz" HEAD
install -m 0644 LICENSE "$ART_DIR/LICENSE"

{
    echo "==== python smoke ===="
    cat "$LOG_DIR/smoke.log"
    echo "==== voxcpm --help (head) ===="
    sed -n '1,40p' "$LOG_DIR/cli-help.log"
    echo "PASS: voxcpm wheel + CLI smoke verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=OpenBMB/VoxCPM
repo=${REPO_URL}
ref=${BRANCH}
version=${WHEEL_VERSION}
tag=${TAG}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python=$(python3 --version 2>&1)
wheel=$(basename "$WHEEL")
artifact=${NAME}-${VERSION}-source.tar.gz
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"
cp "$LOG_DIR/build.log" "$ART_DIR/build.log" 2>/dev/null || true

echo "==== 5. 归档校验 ===="
[ -s "$ART_DIR/$(basename "$WHEEL")" ] || die "wheel 为空"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: VoxCPM 源码编译完成（version=${WHEEL_VERSION} commit=${SHORT_COMMIT}）"
