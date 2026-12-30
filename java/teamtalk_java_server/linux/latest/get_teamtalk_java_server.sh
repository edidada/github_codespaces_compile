#!/usr/bin/env bash
# TeamTalk Java 服务端（蘑菇街开源 IM TeamTalk 的 Java 代理服：seishuchen/TTJavaServer）
# Linux 源码构建：Maven clean package -P product（assembly 打成含依赖的 fat jar）。
# 冒烟：校验 fat jar 清单/入口类与关键依赖类，编译并执行 Smoke 通过反射加载 MainServer。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='teamtalk-java-server'
REPO_URL='https://github.com/seishuchen/TTJavaServer.git'
WORK_DIR="$(pwd)/_teamtalk_java_server_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/TTJavaServer"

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
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "java=$(java -version 2>&1 | head -n 1 || true)"
echo "javac=$(javac -version 2>&1 | head -n 1 || true)"
echo "mvn=$(mvn -version 2>&1 | head -n 1 || true)"
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
for p in git java javac jar mvn python3 tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 取源码（seishuchen/TTJavaServer master） ===="
run clone git -c core.autocrlf=false clone --depth=1 --single-branch \
    --branch master "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="0.0.1-${SHORT_COMMIT}"
JAR_NAME="mogutalk-business-0.0.1-SNAPSHOT.jar"
JAR_PATH="$SRC_DIR/target/$JAR_NAME"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 2. 修正 POM 重复依赖并编译（Maven package，JDK 8） ===="
# 上游 pom.xml 同时声明了 dom4j 1.6 与 1.6.1，Maven 3.10 的严格校验会直接拒绝。
python3 - "$SRC_DIR/pom.xml" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding='utf-8')
pattern = r'\s*<dependency>\s*<groupId>dom4j</groupId>\s*<artifactId>dom4j</artifactId>\s*<version>1\.6\.1</version>\s*</dependency>'
s2, n = re.subn(pattern, '', s, count=1)
if n != 1:
    raise SystemExit('未能定位重复的 dom4j 1.6.1 依赖块')
# Maven 3.10 默认解析到 maven-assembly-plugin 3.8.0，其 assembly 目标已移除；固定 3.7.1 并改用 single。
s2, n = re.subn(
    r'(<artifactId>maven-assembly-plugin</artifactId>)',
    r'\1\n\t\t\t\t<version>3.7.1</version>',
    s2, count=1)
if n != 1:
    raise SystemExit('未能定位 maven-assembly-plugin')
s2, n = re.subn(r'<goal>assembly</goal>', '<goal>single</goal>', s2, count=1)
if n != 1:
    raise SystemExit('未能定位 maven-assembly-plugin 的 assembly 目标')
p.write_text(s2, encoding='utf-8')
print('removed duplicate dom4j 1.6.1 dependency; pinned maven-assembly-plugin 3.7.1 single')
PY
grep -c '<artifactId>dom4j</artifactId>' "$SRC_DIR/pom.xml" | grep -qx '1' || die "dom4j 依赖仍重复"
grep -q '<version>3.7.1</version>' "$SRC_DIR/pom.xml" || die "未固定 maven-assembly-plugin 版本"
run mvn-build mvn -B -ntp -P product -Dmaven.test.skip=true clean package
[ -s "$JAR_PATH" ] || die "未生成 fat jar: $JAR_PATH"
ls -lh "$JAR_PATH" | sed 's/^/  /'
mkdir -p "$WORK_DIR/manifest"
( cd "$WORK_DIR/manifest" && jar xf "$JAR_PATH" META-INF/MANIFEST.MF )
cp "$WORK_DIR/manifest/META-INF/MANIFEST.MF" "$LOG_DIR/jar-manifest.txt"
grep -q 'Main-Class: com.mogujie.ares.MainServer' "$LOG_DIR/jar-manifest.txt" \
    || die "fat jar 缺少 Main-Class 清单"
jar tf "$JAR_PATH" >"$LOG_DIR/jar-contents.txt"
for cls in \
    'com/mogujie/ares/MainServer.class' \
    'com/mogujie/ares/manager/DBManager.class' \
    'com/mogujie/ares/manager/CacheManager.class' \
    'redis/clients/jedis/Jedis.class' \
    'com/mysql/jdbc/Driver.class' \
    'org/jboss/netty/channel/ChannelFactory.class' \
    'org/dom4j/Document.class' \
    'com/alibaba/druid/pool/DruidDataSource.class'; do
    grep -qx "$cls" "$LOG_DIR/jar-contents.txt" || die "fat jar 缺少类 $cls"
done
log "PASS: fat jar 结构完整（$(wc -l <"$LOG_DIR/jar-contents.txt") entries，含 MainServer 与依赖类）"

echo "==== 3. 冒烟：反射加载 MainServer 入口 ===="
SMOKE_DIR="$WORK_DIR/smoke"
mkdir -p "$SMOKE_DIR"
cat >"$SMOKE_DIR/Smoke.java" <<'EOF'
public class Smoke {
    public static void main(String[] args) throws Exception {
        Class<?> c = Class.forName("com.mogujie.ares.MainServer");
        if (c.getMethod("main", String[].class) == null) {
            throw new IllegalStateException("missing main");
        }
        c.getMethod("bootup", int.class);
        System.out.println("SMOKE OK: " + c.getName() + " loaded");
    }
}
EOF
run javac-smoke javac -encoding UTF-8 -cp "$JAR_PATH" -d "$SMOKE_DIR" "$SMOKE_DIR/Smoke.java"
run java-smoke java -cp "$JAR_PATH:$SMOKE_DIR" Smoke
grep -q 'SMOKE OK: com.mogujie.ares.MainServer loaded' "$LOG_DIR/java-smoke.log" \
    || die "MainServer 反射冒烟未通过"
log "PASS: MainServer 类可加载，入口 main/bootup 存在"

echo "==== 4. 打包产物 ===="
PKG_NAME="${NAME}-${VERSION}-linux-x64"
PKG_ROOT="$WORK_DIR/pkg/${PKG_NAME}"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"
cp "$JAR_PATH" "$PKG_ROOT/"
cp "$SRC_DIR/run.sh" "$SRC_DIR/startup.sh" "$SRC_DIR/talkshutdown.sh" \
    "$SRC_DIR/packageproduct.sh" "$PKG_ROOT/" 2>/dev/null || true
chmod +x "$PKG_ROOT"/*.sh 2>/dev/null || true
cp "$SRC_DIR/src/main/resources/"*.properties "$SRC_DIR/src/main/resources/"*.xml \
    "$PKG_ROOT/" 2>/dev/null || true
cp "$SRC_DIR/README.md" "$PKG_ROOT/README.md"
printf '%s\n' "$VERSION" >"$PKG_ROOT/VERSION.txt"

git archive --format=tar --prefix="TTJavaServer-${VERSION}/" HEAD \
    | gzip -n >"$ART_DIR/${NAME}-${VERSION}-source.tar.gz"
tar -C "$WORK_DIR/pkg" -czf "$ART_DIR/${PKG_NAME}.tar.gz" "$PKG_NAME"

{
    echo "==== java -version ===="
    cat "$LOG_DIR/java-version.log" 2>/dev/null || true
    echo "==== mvn -version ===="
    cat "$LOG_DIR/mvn-version.log" 2>/dev/null || true
    echo "==== jar manifest ===="
    cat "$LOG_DIR/jar-manifest.txt"
    echo "==== smoke ===="
    cat "$LOG_DIR/java-smoke.log"
} >"$ART_DIR/BUILD_SMOKE.log"
cp "$LOG_DIR/mvn-build.log" "$ART_DIR/build.log"
cp "$LOG_DIR/jar-contents.txt" "$ART_DIR/jar-contents.txt"

printf '%s\n' "$VERSION" >"$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/COMMIT.txt"
{
    echo "project=seishuchen/TTJavaServer (TeamTalk Java Server)"
    echo "repo=${REPO_URL}"
    echo "ref=master"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "java=$(java -version 2>&1 | head -n 1)"
    echo "mvn=$(mvn -version 2>&1 | head -n 1)"
    echo "artifact=${PKG_NAME}.tar.gz"
    echo "jar=${JAR_NAME}"
    echo "checks=maven-package,jar-manifest,jar-classes,smoke-classload"
} >"$ART_DIR/BUILD-INFO.txt"

echo "==== 5. 产物校验 ===="
[ -s "$ART_DIR/${PKG_NAME}.tar.gz" ] || die "发布包为空"
[ -s "$ART_DIR/${NAME}-${VERSION}-source.tar.gz" ] || die "源码包为空"
tar -tzf "$ART_DIR/${PKG_NAME}.tar.gz" | sed -n '1,60p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 \
    | sort -z | xargs -0 sha256sum >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: TeamTalk Java Server 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
