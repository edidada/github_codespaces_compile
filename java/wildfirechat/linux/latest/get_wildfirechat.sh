#!/usr/bin/env bash
# WildfireChat im-server（wildfirechat/im-server）Linux x86_64 源码构建。
# 野火IM社区版服务端（Java / Maven，模块 broker/common/sdk/distribution）。
# 动态解析最新稳定 tag（X.Y.Z），浅克隆源码；使用 JDK 8 执行
# `mvn -B clean package -Dmaven.test.skip=true`，生成 moquette-broker jar、
# deb/rpm 安装包与 tar.gz 发行包。
# 冒烟：解包 deb 校验 /opt/im-server 下的 jar 与启动脚本，并用 jar tf 检查主类。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='wildfirechat'
REPO_URL='https://github.com/wildfirechat/im-server.git'
DEFAULT_BRANCH='wildfirechat'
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
for p in git java mvn jar tar gzip sha256sum dpkg-deb; do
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
log "version=${VER} commit=${COMMIT}"

echo "==== 2. 安装 rpm 工具（distribution 模块启用 rpm-maven-plugin） ===="
if ! command -v rpm >/dev/null 2>&1; then
    run apt-rpm bash -c 'sudo apt-get update -qq && sudo apt-get install -y --no-install-recommends rpm'
fi
rpm --version

echo "==== 3. Maven 构建 ===="
run mvn-build mvn -B clean package -Dmaven.test.skip=true
ls -la "$SRC_DIR/distribution/target" || true
ls -la "$SRC_DIR/broker/target" || true

DEB="$SRC_DIR/distribution/target/im-server-${VER}.deb"
BUNDLE="$SRC_DIR/distribution/target/distribution-${VER}-bundle-tar.tar.gz"
BROKER_JAR="$SRC_DIR/broker/target/moquette-broker-${VER}.jar"
[ -s "$DEB" ] || die "缺少 deb 产物: $DEB"
[ -s "$BUNDLE" ] || die "缺少发行 tar.gz: $BUNDLE"
[ -s "$BROKER_JAR" ] || die "缺少 broker jar: $BROKER_JAR"

echo "==== 4. 冒烟校验 ===="
run smoke-dpkg dpkg-deb -x "$DEB" "$WORK_DIR/deb-root"
find "$WORK_DIR/deb-root" -maxdepth 6 -type f | sort | head -n 40 || true
STAGE_JAR="$(find "$WORK_DIR/deb-root" -type f -name 'moquette-broker-*.jar' | head -n 1 || true)"
[ -n "$STAGE_JAR" ] || die "deb 中未找到 moquette-broker jar"
[ -n "$(find "$WORK_DIR/deb-root" -type f -path '*/bin/wildfirechat.sh' | head -n 1 || true)" ] \
    || die "deb 中未找到 bin/wildfirechat.sh"
jar tf "$STAGE_JAR" > "$LOG_DIR/smoke-jar.log"
grep -q 'cn/wildfirechat' "$LOG_DIR/smoke-jar.log" \
    || { tail -n 60 "$LOG_DIR/smoke-jar.log" >&2; die "broker jar 缺少 cn/wildfirechat 类"; }
tar -tzf "$BUNDLE" > "$LOG_DIR/smoke-bundle-list.log"
grep -q 'moquette-broker' "$LOG_DIR/smoke-bundle-list.log" || die "发行 tar.gz 中缺少 broker jar"
log "PASS: WildfireChat im-server 冒烟校验通过"

echo "==== 5. 打包产物 ===="
cp -a "$DEB" "$BUNDLE" "$BROKER_JAR" "$ART_DIR/"
if [ -s "$SRC_DIR/distribution/target/im-server-${VER}.rpm" ]; then
    cp -a "$SRC_DIR/distribution/target/im-server-${VER}.rpm" "$ART_DIR/"
fi
cat > "$ART_DIR/BUILD_INFO.txt" <<EOF
name=wildfirechat-im-server
version=${VER}
ref=${REF}
commit=${COMMIT}
java_version=$(java -version 2>&1 | head -n 1)
maven_version=$(mvn -v 2>/dev/null | head -n 1)
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
(cd "$ART_DIR" && sha256sum * > SHA256SUMS)
ls -lh "$ART_DIR"
log "PASS: WildfireChat im-server 构建打包完成（version=${VER} commit=${COMMIT}）"
