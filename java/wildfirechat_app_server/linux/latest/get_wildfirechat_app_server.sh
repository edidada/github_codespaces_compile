#!/usr/bin/env bash
# WildfireChat app_server（wildfirechat/app_server）Linux x86_64 源码构建。
# 野火IM应用服务端（Java / Spring Boot，依赖仓库内 src/lib 系统作用域 jar）。
# 动态解析最新稳定 tag（如 0.75），浅克隆源码；使用 JDK 8 执行
# `mvn -B clean package -Dmaven.test.skip=true`，生成可执行 Spring Boot jar 与 deb，
# 并按上游 build_release.sh 打包 config/systemd/nginx/release_note 发行 tar.gz。
# 冒烟：校验 fat jar 的 BOOT-INF 结构与 cn/wildfirechat 类，解包 deb 检查安装内容。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='wildfirechat_app_server'
REPO_URL='https://github.com/wildfirechat/app_server.git'
DEFAULT_BRANCH='master'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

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
java -version 2>&1 || true
mvn -v || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
for p in git java mvn jar tar gzip sha256sum dpkg-deb unzip; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 解析最新稳定版本并克隆源码 ===="
TAG="$(git ls-remote --tags --refs "$REPO_URL" \
    | awk '{print $2}' | sed 's#refs/tags/##' \
    | grep -E '^v?[0-9]+(\.[0-9]+){1,2}$' | sort -V | tail -n 1 || true)"
if [ -n "${TAG:-}" ]; then REF="$TAG"; else REF="$DEFAULT_BRANCH"; fi
log "解析版本: REF=${REF}"
run clone git clone --depth=1 --branch "$REF" --single-branch "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
VER="${REF#v}"
log "version=${VER} commit=${COMMIT}"

echo "==== 2. Maven 构建 ===="
run mvn-build mvn -B clean package -Dmaven.test.skip=true
ls -la "$SRC_DIR/target" || true

JAR="$SRC_DIR/target/app-${VER}.jar"
DEB="$SRC_DIR/target/app-server-${VER}.deb"
[ -s "$JAR" ] || JAR="$(find "$SRC_DIR/target" -maxdepth 1 -type f -name 'app-*.jar' ! -name '*.original' | head -n 1 || true)"
[ -n "${JAR:-}" ] && [ -s "$JAR" ] || die "未找到 app fat jar"
[ -s "$DEB" ] || die "缺少 deb 产物: $DEB"

echo "==== 3. 冒烟校验 ===="
run smoke-manifest unzip -p "$JAR" META-INF/MANIFEST.MF
grep -q 'org.springframework.boot' "$LOG_DIR/smoke-manifest.log" \
    || { cat "$LOG_DIR/smoke-manifest.log" >&2; die "jar 不是 Spring Boot 可执行 fat jar"; }
jar tf "$JAR" > "$LOG_DIR/smoke-jar.log"
grep -q '^BOOT-INF/classes/' "$LOG_DIR/smoke-jar.log" || die "jar 缺少 BOOT-INF/classes"
grep -q '^BOOT-INF/classes/cn/wildfirechat' "$LOG_DIR/smoke-jar.log" \
    || { grep 'wildfirechat' "$LOG_DIR/smoke-jar.log" | head -n 20; die "jar 缺少 cn/wildfirechat 应用类"; }
run smoke-dpkg dpkg-deb -x "$DEB" "$WORK_DIR/deb-root"
find "$WORK_DIR/deb-root" -maxdepth 6 -type f | sort | head -n 40 || true
[ -n "$(find "$WORK_DIR/deb-root" -type f -name 'app-*.jar' | head -n 1 || true)" ] \
    || die "deb 中未找到 app jar"
[ -d "$WORK_DIR/deb-root/opt/app-server/config" ] || die "deb 中未找到 /opt/app-server/config"
log "PASS: WildfireChat app_server 冒烟校验通过"

echo "==== 4. 打包产物 ===="
STAGE="$WORK_DIR/stage/app-server-release-${VER}"
mkdir -p "$STAGE"
cp -a "$JAR" "$STAGE/app-${VER}.jar"
cp -a "$SRC_DIR/config" "$SRC_DIR/systemd" "$SRC_DIR/nginx" "$SRC_DIR/release_note.md" "$STAGE/"
tar -C "$WORK_DIR/stage" -czf "$ART_DIR/app-server-release-${VER}.tar.gz" "app-server-release-${VER}"
cp -a "$JAR" "$DEB" "$ART_DIR/"
cat > "$ART_DIR/BUILD_INFO.txt" <<EOF
name=wildfirechat-app-server
version=${VER}
ref=${REF}
commit=${COMMIT}
java_version=$(java -version 2>&1 | head -n 1)
maven_version=$(mvn -v 2>/dev/null | head -n 1)
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
(cd "$ART_DIR" && sha256sum * > SHA256SUMS)
ls -lh "$ART_DIR"
log "PASS: WildfireChat app_server 构建打包完成（version=${VER} commit=${COMMIT}）"
