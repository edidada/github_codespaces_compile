#!/usr/bin/env bash
# react-bits（DavidHDev/react-bits）Linux x86_64 静态站点构建。
# 上游是 React + Vite 组件展示站，npm ci 后执行 npm run build
# （含属性文档检查、registry/sounds/llms/sitemap/rss 生成、vite build 与 SEO 校验），
# 随后通过本地 HTTP 服务验证 dist 首页可访问，并打包静态站点 tar.gz。
set -euo pipefail

NAME='react_bits'
REPO_URL='https://github.com/DavidHDev/react-bits.git'
BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/react-bits"
DIST_DIR="$SRC_DIR/dist"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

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
node --version
npm --version
python3 --version
git --version
for p in git node npm python3 tar gzip sha256sum curl; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 取源码与版本 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
PKG_VERSION="$(node -p "require('./package.json').version" 2>/dev/null || true)"
if [ -z "$PKG_VERSION" ] || [ "$PKG_VERSION" = "0.0.0" ]; then
    VERSION="git-${SHORT_COMMIT}"
else
    VERSION="$PKG_VERSION"
fi
log "version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 2. 安装依赖 ===="
run npm-ci npm ci --no-audit --no-fund

echo "==== 3. 构建静态站点 ===="
run build env NODE_OPTIONS=--max-old-space-size=6144 npm run build
[ -s "$DIST_DIR/index.html" ] || die "构建未产出 dist/index.html"
for f in llms.txt sitemap.xml robots.txt; do
    [ -s "$DIST_DIR/$f" ] || die "构建未产出 dist/$f"
done
[ -d "$DIST_DIR/assets" ] || die "构建未产出 dist/assets"
DIST_FILES="$(find "$DIST_DIR" -type f | wc -l | tr -d ' ')"
DIST_SIZE="$(du -sh "$DIST_DIR" | awk '{print $1}')"
log "dist files=${DIST_FILES} size=${DIST_SIZE}"

echo "==== 4. 本地 HTTP 冒烟 ===="
cat > "$WORK_DIR/http-smoke.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
python3 -m http.server 8765 --bind 127.0.0.1 --directory "$1" >"$2" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true' EXIT
ok=0
for _ in $(seq 1 30); do
    if curl -fsS http://127.0.0.1:8765/ -o "$3"; then
        ok=1
        break
    fi
    sleep 1
done
[ "$ok" = "1" ] || { echo "HTTP server did not become ready" >&2; exit 1; }
grep -q '<title>' "$3" || { echo "index missing title" >&2; exit 1; }
grep -qi 'React' "$3" || { echo "index missing React content" >&2; exit 1; }
curl -fsS http://127.0.0.1:8765/llms.txt -o "$4"
grep -qi 'react' "$4" || { echo "llms.txt smoke failed" >&2; exit 1; }
echo "PASS: HTTP server served index.html and llms.txt"
SH
run http-smoke bash "$WORK_DIR/http-smoke.sh" "$DIST_DIR" "$LOG_DIR/http-server.log" "$LOG_DIR/http-index.html" "$LOG_DIR/http-llms.txt"

echo "==== 5. 打包产物 ===="
run dist-tar tar -C "$SRC_DIR" -czf "$ART_DIR/react-bits-${VERSION}-site.tar.gz" dist
run tarball-list tar -tzf "$ART_DIR/react-bits-${VERSION}-site.tar.gz"
grep -q '^dist/index\.html$' "$LOG_DIR/tarball-list.log" || die "站点包缺少 dist/index.html"
grep -q '^dist/llms\.txt$' "$LOG_DIR/tarball-list.log" || die "站点包缺少 dist/llms.txt"
find "$DIST_DIR" -type f -printf '%P\n' | sort > "$ART_DIR/dist-files.txt" || true
cp "$SRC_DIR/LICENSE.md" "$ART_DIR/LICENSE.md" 2>/dev/null || true

{
    echo "==== build (tail) ===="
    tail -n 80 "$LOG_DIR/build.log"
    echo "==== HTTP smoke ===="
    cat "$LOG_DIR/http-smoke.log"
    echo "==== tarball contents (head) ===="
    sed -n '1,80p' "$LOG_DIR/tarball-list.log"
    echo "PASS: react-bits npm build + HTTP index/llms smoke verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=DavidHDev/react-bits
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
node=$(node --version)
npm=$(npm --version)
dist_files=${DIST_FILES}
dist_size=${DIST_SIZE}
artifact=react-bits-${VERSION}-site.tar.gz
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 6. 归档校验 ===="
[ -s "$ART_DIR/react-bits-${VERSION}-site.tar.gz" ] || die "站点包为空"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: react-bits 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
