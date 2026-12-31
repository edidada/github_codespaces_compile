#!/usr/bin/env bash
# Turms（turms-im/turms）Linux x86_64 源码构建。
# Turms 是 Java 编写的开源即时通讯引擎，包含 turms-gateway（接入网关）与
# turms-service（业务服务）等模块。上游仅有 v0.10.0-SNAPSHOT 开发 tag，因此
# 跟踪默认分支 develop HEAD；使用 JDK 25 + Maven 构建 Spring Boot 可执行 jar
# （-exec.jar）及插件 jar，冒烟校验 fat jar 结构与主类，并打包发行 tar.gz。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='turms'
REPO_URL='https://github.com/turms-im/turms.git'
DEFAULT_BRANCH='develop'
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
        tail -n 260 "$logf" >&2 || true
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
for p in git java mvn jar unzip tar gzip sha256sum; do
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
VER="$(sed -n 's:.*<revision>\(.*\)</revision>.*:\1:p' pom.xml | head -n 1 | tr -d '[:space:]')"
[ -n "${VER:-}" ] || VER='0.10.0-SNAPSHOT'
log "version=${VER} commit=${COMMIT}"

echo "==== 2. Maven 构建（JDK 25） ===="
run mvn-build mvn -B -Dmaven.test.skip=true -Dspotless.check.skip=true \
    -pl turms-gateway,turms-service,turms-plugins/turms-plugin-antispam,turms-plugins/turms-plugin-livekit,turms-plugins/turms-plugin-minio,turms-plugins/turms-plugin-push,turms-plugins/turms-plugin-rasa \
    -am package
ls -la "$SRC_DIR/turms-gateway/target" || true
ls -la "$SRC_DIR/turms-service/target" || true

GW_JAR="$(find "$SRC_DIR/turms-gateway/target" -maxdepth 1 -type f -name 'turms-gateway-*-exec.jar' | head -n 1 || true)"
SVC_JAR="$(find "$SRC_DIR/turms-service/target" -maxdepth 1 -type f -name 'turms-service-*-exec.jar' | head -n 1 || true)"
[ -s "${GW_JAR:-}" ] || die "未生成 turms-gateway -exec.jar"
[ -s "${SVC_JAR:-}" ] || die "未生成 turms-service -exec.jar"

echo "==== 3. 冒烟校验 ===="
for j in "$GW_JAR" "$SVC_JAR"; do
    b="$(basename "$j")"
    unzip -p "$j" META-INF/MANIFEST.MF > "$LOG_DIR/smoke-manifest-${b}.log" 2>&1 || true
    grep -q 'org.springframework.boot' "$LOG_DIR/smoke-manifest-${b}.log" \
        || { cat "$LOG_DIR/smoke-manifest-${b}.log" >&2; die "$b 不是 Spring Boot fat jar"; }
    grep -q 'Start-Class' "$LOG_DIR/smoke-manifest-${b}.log" || die "$b manifest 缺少 Start-Class"
    jar tf "$j" > "$LOG_DIR/smoke-jar-${b}.log"
    grep -q '^BOOT-INF/classes/im/turms' "$LOG_DIR/smoke-jar-${b}.log" \
        || { grep 'BOOT-INF/classes' "$LOG_DIR/smoke-jar-${b}.log" | head -n 10; die "$b 缺少 im/turms 类"; }
    log "PASS: $b Spring Boot fat jar 校验通过（$(du -h "$j" | cut -f1)）"
done

echo "==== 4. 打包产物 ===="
STAGE="$WORK_DIR/stage/turms-${VER}"
mkdir -p "$STAGE/config/gateway" "$STAGE/config/service" "$STAGE/plugins" "$STAGE/bin"
cp -a "$GW_JAR" "$STAGE/bin/turms-gateway-${VER}-exec.jar"
cp -a "$SVC_JAR" "$STAGE/bin/turms-service-${VER}-exec.jar"
cp -a "$SRC_DIR/turms-gateway/src/main/resources/." "$STAGE/config/gateway/"
cp -a "$SRC_DIR/turms-service/src/main/resources/." "$STAGE/config/service/"
find "$SRC_DIR/turms-plugins" -maxdepth 3 -type f -path '*/target/*.jar' \
    ! -name '*-sources.jar' ! -name 'original-*' ! -name '*-tests.jar' -exec cp -a {} "$STAGE/plugins/" \; 2>/dev/null || true
cp -a "$SRC_DIR/README.md" "$SRC_DIR/LICENSE" "$SRC_DIR/pom.xml" "$STAGE/"
tar -C "$WORK_DIR/stage" -czf "$ART_DIR/turms-${VER}-linux-amd64.tar.gz" "turms-${VER}"
cat > "$ART_DIR/BUILD_INFO.txt" <<EOF
name=turms
version=${VER}
ref=${REF}
commit=${COMMIT}
java_version=$(java -version 2>&1 | head -n 1)
maven_version=$(mvn -v 2>/dev/null | head -n 1)
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
artifacts=turms-gateway-exec.jar turms-service-exec.jar plugins
EOF
(cd "$ART_DIR" && sha256sum * > SHA256SUMS)
ls -lh "$ART_DIR"
log "PASS: Turms 构建打包完成（version=${VER} commit=${COMMIT}）"
