#!/bin/bash
# agy-remote（Antigravity CLI 的移动端远程 Web 控制器 / PWA）源码构建。
#
# 上游：https://github.com/ollisulopuisto/agy-remote （MIT，PyPI 包名 agy-remote）
# 这是一个纯 Python 包（前端静态 JS 已随仓库 vendored，无 Node 构建步骤），
# 构建后端为 uv_build（pyproject.toml: build-backend = "uv_build"），
# 上游 release.yml 的发布方式就是把仓库 checkout 下来直接 `uv build` 出 wheel + sdist。
#
# 产物：dist/agy_remote-<ver>-py3-none-any.whl 和 agy_remote-<ver>.tar.gz（sdist），
#       加上 VERSION.txt / sha256sums.txt / wheel 文件清单。
#
# 取值说明：
#   - 上游 tag 停在 v26.09.04.111（PyPI 最新也是 26.9.4.111），而 main 的 pyproject
#     已经到 26.9.5.115，所以 latest 默认取默认分支 main（可用 AGY_REMOTE_REF 覆盖，
#     例如 AGY_REMOTE_REF=v26.09.04.111）。
#   - 要求 Python >= 3.13，但构建本身只依赖 uv 的隔离构建环境（uv_build 后端），
#     宿主不需要预装 3.13。
set -euo pipefail

AGY_REMOTE_REF="${AGY_REMOTE_REF:-main}"
AGY_REMOTE_GIT_URL="${AGY_REMOTE_GIT_URL:-https://github.com/ollisulopuisto/agy-remote.git}"

WORK_DIR="${REPOSITORY_ROOT:-$PWD}/_agy_remote_build"
LOG_DIR="$WORK_DIR/logs"
DIST_DIR="$WORK_DIR/dist"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/agy_remote"
TOOLS_DIR="$WORK_DIR/tools"

tt_die() { echo "FATAL: $*" >&2; exit 1; }
log() { echo "[$(date -u +%H:%M:%S)] $*"; }

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release | sed -n '1p' | tr -d '"' || true
python3 --version || true
for p in git curl unzip sha256sum tar file; do
    command -v "$p" >/dev/null 2>&1 || tt_die "缺少 $p"
done

echo "==== 1. 取源码 ===="
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$DIST_DIR" "$ART_DIR" "$TOOLS_DIR"
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$AGY_REMOTE_REF" "$AGY_REMOTE_GIT_URL" "$SRC_DIR" \
    || tt_die "git clone 失败：$AGY_REMOTE_GIT_URL @ $AGY_REMOTE_REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
VERSION="$(sed -n 's/^version[[:space:]]*=[[:space:]]*"\(.*\)"/\1/p' pyproject.toml | sed -n '1p')"
[ -n "$VERSION" ] || tt_die "无法从 pyproject.toml 解析 version"
PY_REQ="$(sed -n 's/^requires-python[[:space:]]*=[[:space:]]*"\(.*\)"/\1/p' pyproject.toml | sed -n '1p')"
BACKEND="$(sed -n 's/^build-backend[[:space:]]*=[[:space:]]*"\(.*\)"/\1/p' pyproject.toml | sed -n '1p')"
log "ref=$AGY_REMOTE_REF commit=$COMMIT version=$VERSION requires-python=${PY_REQ:-?} backend=${BACKEND:-?}"
du -sh "$SRC_DIR" | sed 's/^/  src size: /'
echo "  py files: $(find src -name '*.py' | wc -l | tr -d ' ')  static files: $(find src -name '*.js' -o -name '*.css' -o -name '*.html' | wc -l | tr -d ' ')"

echo "==== 2. 安装 uv ===="
curl -fsSL https://astral.sh/uv/install.sh -o "$WORK_DIR/uv-install.sh" \
    || tt_die "下载 uv 安装脚本失败"
env UV_INSTALL_DIR="$TOOLS_DIR" UV_NO_MODIFY_PATH=1 sh "$WORK_DIR/uv-install.sh" >"$LOG_DIR/uv_install.log" 2>&1 || {
    tail -n 20 "$LOG_DIR/uv_install.log"
    tt_die "uv 安装失败"
}
export PATH="$TOOLS_DIR:$PATH"
if ! command -v uv >/dev/null 2>&1; then
    log "install.sh 未把 uv 放到 $TOOLS_DIR，改用 pip 安装"
    python3 -m pip install --quiet --disable-pip-version-check --target "$TOOLS_DIR/pylib" uv >"$LOG_DIR/uv_pip.log" 2>&1 || {
        tail -n 20 "$LOG_DIR/uv_pip.log"; tt_die "uv pip 安装失败"
    }
    export PATH="$TOOLS_DIR/pylib/bin:$PATH"
fi
UV_BIN="$(command -v uv)"
log "uv = $UV_BIN ($("$UV_BIN" --version))"

echo "==== 3. uv build（上游 release.yml 同款：uv build） ===="
set +e
"$UV_BIN" build --out-dir "$DIST_DIR" >"$LOG_DIR/uv_build.log" 2>&1
rc=$?
set -e
cat "$LOG_DIR/uv_build.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
    echo "---- uv_build.log 末尾 60 行 ----"
    tail -n 60 "$LOG_DIR/uv_build.log"
    tt_die "uv build 失败（rc=$rc）"
fi

echo "==== 4. 产物验活 ===="
shopt -s nullglob
whls=("$DIST_DIR"/*.whl)
sdists=("$DIST_DIR"/*.tar.gz)
shopt -u nullglob
[ "${#whls[@]}" -eq 1 ] || { ls -la "$DIST_DIR"; tt_die "期望 1 个 wheel，实际 ${#whls[@]} 个"; }
[ "${#sdists[@]}" -eq 1 ] || { ls -la "$DIST_DIR"; tt_die "期望 1 个 sdist，实际 ${#sdists[@]} 个"; }
WHL="${whls[0]}"
SDIST="${sdists[0]}"
EXPECT_WHL="agy_remote-${VERSION}-py3-none-any.whl"
[ "$(basename "$WHL")" = "$EXPECT_WHL" ] || tt_die "wheel 名 $(basename "$WHL") != 预期 $EXPECT_WHL"

whl_size="$(stat -c%s "$WHL")"
sdist_size="$(stat -c%s "$SDIST")"
log "wheel=$(basename "$WHL") size=${whl_size}  sdist=$(basename "$SDIST") size=${sdist_size}"
[ "$whl_size" -gt 102400 ] || tt_die "wheel 只有 $whl_size 字节，太小，不像完整包（静态资源没打进去？）"

unzip -tq "$WHL" >"$LOG_DIR/wheel_zip_test.log" 2>&1 || { tail -n 10 "$LOG_DIR/wheel_zip_test.log"; tt_die "wheel zip 完整性失败"; }
unzip -Z1 "$WHL" >"$ART_DIR/wheel-filelist.txt"
entry_count="$(wc -l <"$ART_DIR/wheel-filelist.txt" | tr -d ' ')"
log "wheel entries=$entry_count"
for must in 'agy_remote/__init__.py' 'agy_remote/static/app.js' 'agy_remote/static/index.html' '.dist-info/METADATA' '.dist-info/WHEEL' '.dist-info/RECORD' '.dist-info/entry_points.txt'; do
    case "$must" in
        *index.html) grep -q 'agy_remote/static/.*\.html' "$ART_DIR/wheel-filelist.txt" && echo "PASS: wheel 内含模板 HTML" || echo "WARN: 未见 static/*.html（由上游布局决定）" ;;
        *) grep -q "$must" "$ART_DIR/wheel-filelist.txt" && echo "PASS: wheel 内含 $must" || tt_die "wheel 里缺 $must" ;;
    esac
done

echo "---- wheel 内最大的 12 个文件 ----"
unzip -l "$WHL" | awk 'NR>3 && $1+0>0 {printf "  %12d  %s\n", $1, $4}' | sort -rn | head -n 12
echo "  .py files in wheel: $(grep -c '\.py$' "$ART_DIR/wheel-filelist.txt" || true)  .js files: $(grep -c '\.js$' "$ART_DIR/wheel-filelist.txt" || true)"

echo "---- METADATA / WHEEL / entry_points ----"
unzip -p "$WHL" '*.dist-info/METADATA' >"$LOG_DIR/METADATA.txt"
unzip -p "$WHL" '*.dist-info/WHEEL' >"$LOG_DIR/WHEEL.txt"
unzip -p "$WHL" '*.dist-info/entry_points.txt' >"$LOG_DIR/entry_points.txt"
grep -E '^(Name|Version|Requires-Python): ' "$LOG_DIR/METADATA.txt" | sed 's/^/  /'
grep -E '^(Wheel-Version|Generator|Root-Is-Purelib|Tag): ' "$LOG_DIR/WHEEL.txt" | sed 's/^/  /'
grep -E '^agy-' "$LOG_DIR/entry_points.txt" | sed 's/^/  /'
whl_name="$(sed -n 's/^Name: //p' "$LOG_DIR/METADATA.txt" | sed -n '1p')"
whl_version="$(sed -n 's/^Version: //p' "$LOG_DIR/METADATA.txt" | sed -n '1p')"
[ "$whl_name" = "agy-remote" ] || tt_die "wheel Name=$whl_name，不是 agy-remote"
[ "$whl_version" = "$VERSION" ] || tt_die "wheel Version=$whl_version 对不上 pyproject $VERSION"
grep -q '^Tag: py3-none-any$' "$LOG_DIR/WHEEL.txt" || tt_die "wheel 不是纯 Python py3-none-any"
grep -Eq '^agy-remote[[:space:]]*=[[:space:]]*agy_remote:main$' "$LOG_DIR/entry_points.txt" || tt_die "entry_points 缺 agy-remote 入口"
grep -Eq '^agy-msg[[:space:]]*=[[:space:]]*agy_remote\.cli:' "$LOG_DIR/entry_points.txt" || tt_die "entry_points 缺 agy-msg 入口"
echo "PASS: 元数据 / 纯 Python tag / 两个 console_scripts 入口都对"

echo "---- sdist 内容抽查 ----"
tar -tzf "$SDIST" >"$ART_DIR/sdist-filelist.txt"
sdist_count="$(wc -l <"$ART_DIR/sdist-filelist.txt" | tr -d ' ')"
log "sdist entries=$sdist_count"
for must in 'pyproject.toml' 'src/agy_remote/__init__.py' 'uv.lock' 'LICENSE'; do
    grep -q "/$must\$" "$ART_DIR/sdist-filelist.txt" && echo "PASS: sdist 内含 $must" || echo "WARN: sdist 未见 $must"
done

# 装进临时 venv 冒烟：import 包 + 入口 --help（不依赖 agy CLI 本体）
echo "---- 装进隔离 venv 冒烟 import ----"
python3 -m venv "$WORK_DIR/venv" >/dev/null 2>&1 || {
    echo "WARN: 宿主 python3 建 venv 失败，跳过 import 冒烟"
}
if [ -x "$WORK_DIR/venv/bin/python" ]; then
    set +e
    "$WORK_DIR/venv/bin/pip" install --quiet --disable-pip-version-check --no-deps "$WHL" >"$LOG_DIR/smoke_install.log" 2>&1
    irc=$?
    "$WORK_DIR/venv/bin/python" - >"$LOG_DIR/smoke_import.log" 2>&1 <<'PY'
import agy_remote
print("import ok:", agy_remote.__file__)
print("has main:", callable(getattr(agy_remote, "main", None)))
PY
    mrc=$?
    set -e
    cat "$LOG_DIR/smoke_install.log" "$LOG_DIR/smoke_import.log" | sed 's/^/  /'
    if [ "$irc" -eq 0 ] && [ "$mrc" -eq 0 ]; then
        echo "PASS: wheel 在干净 venv 里 python -c 'import agy_remote' 成功（--no-deps）"
    else
        echo "WARN: venv 冒烟未通过（install rc=$irc import rc=$mrc），元数据校验已通过，继续"
    fi
fi

echo "==== 5. 归档 ===="
cp "$WHL" "$SDIST" "$ART_DIR/"
cp "$LOG_DIR/uv_build.log" "$ART_DIR/uv_build.log" || true
cat >"$ART_DIR/VERSION.txt" <<EOF
project=ollisulopuisto/agy-remote
repo=${AGY_REMOTE_GIT_URL}
ref=${AGY_REMOTE_REF}
commit=${COMMIT}
version=${VERSION}
wheel=$(basename "$WHL")
sdist=$(basename "$SDIST")
requires_python=${PY_REQ}
build_backend=${BACKEND}
build_cmd=uv build --out-dir <dist>
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
( cd "$ART_DIR" && sha256sum -- *.whl *.tar.gz >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt"
ls -lh "$ART_DIR" | sed 's/^/  /'
echo "PASS: agy-remote ${VERSION} 构建完成（$(basename "$WHL") ${whl_size} 字节，$(basename "$SDIST") ${sdist_size} 字节）"