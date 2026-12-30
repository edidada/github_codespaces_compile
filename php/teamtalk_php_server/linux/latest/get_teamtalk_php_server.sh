#!/usr/bin/env bash
# TeamTalk PHP 服务端（蘑菇街开源 IM TeamTalk 的 Web 后台：mogutt/TTPHPServer develop，Yii 1.x）
# PHP 为解释型语言，无原生编译产物：对全部 PHP 文件做 php -l 语法检查，
# 并用 Yii 引导 Web 应用（SQLite 冒烟配置）验证框架、配置与控制器可装载。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='teamtalk-php-server'
REPO_URL='https://github.com/mogutt/TTPHPServer.git'
WORK_DIR="$(pwd)/_teamtalk_php_server_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/TTPHPServer"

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
echo "php=$(php -v 2>&1 | head -n 1 || true)"
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
for p in git php tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 系统依赖（PHP CLI 及常用扩展） ===="
if ! command -v php >/dev/null 2>&1; then
    run apt-update sudo apt-get update -qq
    run apt-install sudo apt-get install -y --no-install-recommends \
        ca-certificates git php-cli php-mbstring php-xml php-sqlite3 php-mysql
else
    for ext in mbstring xml pdo_sqlite pdo_mysql; do
        php -m | grep -qi "^${ext}$" || die "当前 PHP 缺少扩展 ${ext}"
    done
    log "PASS: 使用工作流预装的 PHP $(php -r 'echo PHP_VERSION;')"
fi

echo "==== 2. 取源码（mogutt/TTPHPServer develop） ===="
run clone git -c core.autocrlf=false clone --depth=1 --single-branch \
    --branch develop "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="0.0.1-${SHORT_COMMIT}"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. PHP 语法检查（php -l 全量） ===="
PHP_COUNT="$(find "$SRC_DIR/TT" -type f -name '*.php' | wc -l)"
[ "$PHP_COUNT" -gt 0 ] || die "未找到 PHP 源文件"
log "发现 ${PHP_COUNT} 个 PHP 文件"
run php-lint bash -c "find '$SRC_DIR/TT' -type f -name '*.php' -print0 | xargs -0 -n1 -P4 php -l"
grep -c '^No syntax errors detected' "$LOG_DIR/php-lint.log" | awk -v n="$PHP_COUNT" '{ if ($1 < n) exit 1 }' \
    || die "存在未通过 php -l 的 PHP 文件"
log "PASS: ${PHP_COUNT} 个 PHP 文件全部通过语法检查"

echo "==== 4. 冒烟：Yii Web 应用引导 ===="
SMOKE_DIR="$WORK_DIR/smoke"
mkdir -p "$SMOKE_DIR" "$SRC_DIR/TT/protected/runtime" "$SRC_DIR/TT/assets"
cat >"$SRC_DIR/TT/protected/config/db.php" <<'EOF'
<?php
return array(
    'connectionString' => 'sqlite:' . dirname(__FILE__) . '/../runtime/smoke.db',
    'emulatePrepare' => true,
    'charset' => 'utf8',
);
EOF
cat >"$SMOKE_DIR/boot.php" <<'EOF'
<?php
error_reporting(E_ALL & ~E_DEPRECATED & ~E_STRICT);
require __DIR__ . '/../TTPHPServer/TT/framework/yii.php';
$app = Yii::createWebApplication(__DIR__ . '/../TTPHPServer/TT/protected/config/main.php');
if ($app->name !== 'TT') {
    throw new RuntimeException('unexpected app name: ' . $app->name);
}
if ($app->defaultController !== 'site/login') {
    throw new RuntimeException('unexpected default controller: ' . $app->defaultController);
}
echo 'SMOKE OK: Yii ' . Yii::getVersion() . ' app=' . $app->name
    . ' defaultController=' . $app->defaultController . PHP_EOL;
EOF
run php-smoke php "$SMOKE_DIR/boot.php"
grep -q 'SMOKE OK: Yii' "$LOG_DIR/php-smoke.log" || die "Yii 引导冒烟未输出 SMOKE OK"
log "PASS: Yii 应用引导成功（$(cat "$LOG_DIR/php-smoke.log" | head -n 1)）"

echo "==== 5. 打包产物 ===="
PKG_NAME="${NAME}-${VERSION}-linux-x64"
PKG_ROOT="$WORK_DIR/pkg/${PKG_NAME}"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"
cp -a "$SRC_DIR/TT" "$PKG_ROOT/TT"
rm -f "$PKG_ROOT/TT/protected/config/db.php"
find "$PKG_ROOT" -name '.DS_Store' -delete
cat >"$PKG_ROOT/TT/protected/config/db.php.example" <<'EOF'
<?php
// 复制为 db.php 并按实际 MySQL 环境修改
return array(
    'connectionString' => 'mysql:host=127.0.0.1;dbname=ttim',
    'emulatePrepare' => true,
    'username' => 'root',
    'password' => '',
    'charset' => 'utf8',
);
EOF
cp "$SRC_DIR/README.md" "$PKG_ROOT/README.md"
cp "$SRC_DIR/.gitignore" "$PKG_ROOT/.gitignore" 2>/dev/null || true
printf '%s\n' "$VERSION" >"$PKG_ROOT/VERSION.txt"

git archive --format=tar --prefix="TTPHPServer-${VERSION}/" HEAD \
    | gzip -n >"$ART_DIR/${NAME}-${VERSION}-source.tar.gz"
tar -C "$WORK_DIR/pkg" -czf "$ART_DIR/${PKG_NAME}.tar.gz" "$PKG_NAME"

{
    echo "==== php -v ===="
    php -v
    echo "==== php -m ===="
    php -m
    echo "==== lint summary ===="
    echo "files=${PHP_COUNT}"
    tail -n 5 "$LOG_DIR/php-lint.log"
    echo "==== smoke ===="
    cat "$LOG_DIR/php-smoke.log"
} >"$ART_DIR/BUILD_SMOKE.log"
cp "$LOG_DIR/php-lint.log" "$ART_DIR/php-lint.log"

printf '%s\n' "$VERSION" >"$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/COMMIT.txt"
{
    echo "project=mogutt/TTPHPServer (TeamTalk PHP Server)"
    echo "repo=${REPO_URL}"
    echo "ref=develop"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "php=$(php -v | head -n 1)"
    echo "artifact=${PKG_NAME}.tar.gz"
    echo "checks=php-lint-all,yii-bootstrap-smoke"
} >"$ART_DIR/BUILD-INFO.txt"

echo "==== 6. 产物校验 ===="
[ -s "$ART_DIR/${PKG_NAME}.tar.gz" ] || die "发布包为空"
[ -s "$ART_DIR/${NAME}-${VERSION}-source.tar.gz" ] || die "源码包为空"
tar -tzf "$ART_DIR/${PKG_NAME}.tar.gz" | sed -n '1,60p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 \
    | sort -z | xargs -0 sha256sum >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: TeamTalk PHP Server 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
