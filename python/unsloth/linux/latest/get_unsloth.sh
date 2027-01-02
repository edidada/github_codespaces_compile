#!/usr/bin/env bash
# unsloth（unslothai/unsloth）Linux x86_64 Python 源码构建。
# 上游为 LLM 微调/运行框架 + Studio 前端/后端，构建流程参考上游 wheel-smoke CI：
#   1. 克隆 main，从 unsloth/_version.py 解析版本
#   2. studio/frontend 执行 npm ci + npm run build（校验 CSS 产物大小）
#   3. python -m build 产出 sdist + py3-none-any wheel
#   4. twine check --strict、wheel 内容完整性校验（前端 dist 打入、源码/锁文件排除）
#   5. 独立 venv 安装 Studio 后端依赖 + --no-deps 安装 wheel，
#      验证 studio.backend.main:app 导入、unsloth --version/--help 冒烟
# 不下载任何模型权重或 GPU 栈。
set -euo pipefail

NAME='unsloth'
REPO_URL='https://github.com/unslothai/unsloth.git'
BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/unsloth"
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
    log "开始 ${step}: $*"
    set +e
    "$@" >"$logf" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "---- ${step} 失败（exit=${rc}），日志末尾 ----" >&2
        tail -n 240 "$logf" >&2 || true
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
uv --version
node --version
npm --version
git --version
for p in git python3 uv node npm tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 取源码与版本 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(sed -n 's/^__version__[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' unsloth/_version.py | head -n 1)"
[ -n "$VERSION" ] || die "无法从 unsloth/_version.py 解析版本"
log "version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 2. 构建 Studio 前端 ===="
cd "$SRC_DIR/studio/frontend"
run npm-ci npm ci --no-fund --no-audit
run frontend-build npm run build
[ -s "$SRC_DIR/studio/frontend/dist/index.html" ] || die "前端构建未产出 dist/index.html"
MAX_CSS_SIZE="$(find "$SRC_DIR/studio/frontend/dist/assets" -name '*.css' -exec wc -c {} + 2>/dev/null | sort -n | tail -1 | awk '{print $1}')"
[ -n "$MAX_CSS_SIZE" ] || die "前端构建未产出 CSS"
[ "$MAX_CSS_SIZE" -ge 100000 ] || die "最大 CSS 仅 ${MAX_CSS_SIZE} 字节（预期 >100KB）"
log "frontend dist built, max css=${MAX_CSS_SIZE} bytes"

echo "==== 3. 构建 Python sdist 与 wheel ===="
cd "$SRC_DIR"
run install-build-deps python3 -m pip install --quiet --upgrade pip build twine
run build-python python3 -m build --outdir "$DIST_DIR"
WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name 'unsloth-*.whl' | head -n 1)"
SDIST="$(find "$DIST_DIR" -maxdepth 1 -name 'unsloth-*.tar.gz' | head -n 1)"
[ -n "$WHEEL" ] && [ -s "$WHEEL" ] || die "缺少 unsloth wheel"
[ -n "$SDIST" ] && [ -s "$SDIST" ] || die "缺少 unsloth sdist"
log "wheel=$(basename "$WHEEL") sdist=$(basename "$SDIST")"

echo "==== 4. 校验发行包 ===="
run twine-check python3 -m twine check --strict "$WHEEL" "$SDIST"

cat > "$WORK_DIR/wheel_sanity.py" <<'PY'
import sys
import zipfile

version = sys.argv[1]
wheel = sys.argv[2]
with zipfile.ZipFile(wheel) as z:
    names = z.namelist()
    checks = {
        "no package-lock": not any(s.endswith("studio/frontend/package-lock.json") for s in names),
        "no frontend public": not any("studio/frontend/public/" in s for s in names),
        "no frontend src": not any("studio/frontend/src/" in s for s in names),
        "frontend dist shipped": any(s.endswith("studio/frontend/dist/index.html") for s in names),
        "shortcut icons shipped": all(
            any(s.endswith(f"studio/frontend/dist/{f}") for s in names)
            for f in ("rounded-512.png", "unsloth.ico")
        ),
        "oxc lockfile shipped": any(s.endswith("oxc-validator/package-lock.json") for s in names),
        "no node_modules": not any("studio/frontend/node_modules/" in s for s in names),
        "no bun.lock": not any(s.endswith("studio/frontend/bun.lock") for s in names),
        "unsloth package shipped": any(s == "unsloth/__init__.py" for s in names),
        "unsloth_cli shipped": any(s == "unsloth_cli/__init__.py" for s in names),
        "studio backend shipped": any(s == "studio/backend/main.py" for s in names),
    }
    js = [
        s for s in names
        if "studio/frontend/dist/assets/" in s and s.endswith(".js") and "/index-" in s
    ]
    if not js:
        print("FAIL: no main bundle index-*.js in wheel")
        sys.exit(2)
    data = z.read(js[0]).decode("utf-8", "replace")
    hits = data.count("unstable_Provider:")
    print(f"main bundle: {js[0]}")
    print(f"unstable_Provider hits: {hits}")
    checks["frontend bundle sane"] = hits < 4
    metadata = next((s for s in names if s.endswith(".dist-info/METADATA")), None)
    if metadata is None:
        checks["dist-info metadata shipped"] = False
    else:
        meta = z.read(metadata).decode("utf-8", "replace")
        ver_lines = [line for line in meta.splitlines() if line.startswith("Version: ")]
        actual = ver_lines[0].split(": ", 1)[1].strip() if ver_lines else ""
        checks["metadata version matches"] = actual == version
        print(f"metadata version: {actual} (expected {version})")
    print(f"wheel files: {len(names)}")
    for k, v in checks.items():
        print(f"  [{'PASS' if v else 'FAIL'}] {k}")
    sys.exit(0 if all(checks.values()) else 1)
PY
run wheel-sanity python3 "$WORK_DIR/wheel_sanity.py" "$VERSION" "$WHEEL"

echo "==== 5. 独立 venv 安装并冒烟 ===="
run create-venv uv venv "$RUN_VENV_DIR" --python "$(command -v python3)"
[ -x "$RUN_VENV_DIR/bin/python" ] || die "uv venv 未创建运行环境"
run install-backend-deps uv pip install --python "$RUN_VENV_DIR/bin/python" -r "$SRC_DIR/studio/backend/requirements/studio.txt"
run install-extra-deps uv pip install --python "$RUN_VENV_DIR/bin/python" \
    python-multipart aiofiles sqlalchemy cryptography \
    pyyaml jinja2 mammoth unpdf requests 'numpy<3'
run install-wheel uv pip install --python "$RUN_VENV_DIR/bin/python" --no-deps "$WHEEL"
[ -x "$RUN_VENV_DIR/bin/unsloth" ] || die "安装 wheel 后缺少 unsloth CLI"
run freeze bash -c 'uv pip freeze --python "$1" > "$2"' _ "$RUN_VENV_DIR/bin/python" "$LOG_DIR/installed-packages.txt"

run backend-import bash -c 'cd /tmp && "$1" -c "from studio.backend.main import app; print(\"Unsloth backend OK:\", app.title)"' _ "$RUN_VENV_DIR/bin/python"
grep -q 'Unsloth backend OK' "$LOG_DIR/backend-import.log" || { cat "$LOG_DIR/backend-import.log" >&2; die "Studio 后端导入冒烟失败"; }
run cli-version bash -c 'cd /tmp && "$1" --version' _ "$RUN_VENV_DIR/bin/unsloth"
grep -Fq "$VERSION" "$LOG_DIR/cli-version.log" || { cat "$LOG_DIR/cli-version.log" >&2; die "unsloth --version 未显示版本 ${VERSION}"; }
run cli-help bash -c 'cd /tmp && "$1" --help' _ "$RUN_VENV_DIR/bin/unsloth"
grep -qi 'studio' "$LOG_DIR/cli-help.log" || die "unsloth --help 缺少 studio 命令"
grep -qi 'train' "$LOG_DIR/cli-help.log" || die "unsloth --help 缺少 train 命令"

echo "==== 6. 打包产物 ===="
cp "$WHEEL" "$SDIST" "$ART_DIR/"
cp "$LOG_DIR/installed-packages.txt" "$ART_DIR/"
cp "$SRC_DIR/LICENSE" "$ART_DIR/LICENSE" 2>/dev/null || true
cp "$SRC_DIR/README.md" "$ART_DIR/README.md" 2>/dev/null || true

{
    echo "==== build (tail) ===="
    tail -n 100 "$LOG_DIR/build-python.log"
    echo "==== twine check ===="
    cat "$LOG_DIR/twine-check.log"
    echo "==== wheel sanity ===="
    cat "$LOG_DIR/wheel-sanity.log"
    echo "==== backend import ===="
    cat "$LOG_DIR/backend-import.log"
    echo "==== cli --version ===="
    cat "$LOG_DIR/cli-version.log"
    echo "==== cli --help ===="
    cat "$LOG_DIR/cli-help.log"
    echo "PASS: unsloth frontend + sdist/wheel + twine + backend/CLI smoke verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=unslothai/unsloth
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python=$(python3 --version)
uv=$(uv --version)
node=$(node --version)
npm=$(npm --version)
max_css_bytes=${MAX_CSS_SIZE}
wheel=$(basename "$WHEEL")
sdist=$(basename "$SDIST")
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 7. 归档校验 ===="
[ -s "$ART_DIR/$(basename "$WHEEL")" ] || die "artifact 缺少 wheel"
[ -s "$ART_DIR/$(basename "$SDIST")" ] || die "artifact 缺少 sdist"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: unsloth 源码构建完成（version=${VERSION} commit=${SHORT_COMMIT}）"
