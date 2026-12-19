#!/usr/bin/env bash
#
# pgvector（pgvector/pgvector，PostgreSQL 向量扩展，C）Linux 源码编译。
# 上游构建入口即 PGXS Makefile：make && make install，产物为 vector.so
# 与 extension/vector.control + vector--*.sql。脚本使用 runner 默认 PostgreSQL
# dev 包编译，并启动临时本地实例验证 CREATE EXTENSION vector 与距离查询。
set -euo pipefail

WORK_DIR="$(pwd)/_pgvector_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/pgvector"
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release | sed -n '1p' | tr -d '"'
gcc --version | sed -n '1p'
pg_config --version 2>/dev/null || true

echo "==== 1. 安装 PostgreSQL 开发环境 ===="
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends build-essential
if ! command -v pg_config >/dev/null 2>&1; then
  sudo apt-get install -y --no-install-recommends postgresql postgresql-server-dev-all
fi
PG_CONFIG="$(command -v pg_config)"
pg_version="$("$PG_CONFIG" --version)"
pg_major="$("$PG_CONFIG" --version | sed -E 's/^PostgreSQL ([0-9]+).*/\1/')"
# runner 预装的是 PGDG PostgreSQL（如 16.16），不能装 Ubuntu 源里的
# postgresql-server-dev-all（会与 postgresql-common 版本冲突）；按 pg_config
# 主版本补齐匹配的 server headers 和 server 二进制。
if [ ! -f "$("$PG_CONFIG" --includedir-server)/postgres.h" ]; then
  sudo apt-get install -y --no-install-recommends "postgresql-server-dev-${pg_major}"
fi
pg_bindir="$("$PG_CONFIG" --bindir)"
if [ ! -x "$pg_bindir/initdb" ]; then
  sudo apt-get install -y --no-install-recommends "postgresql-${pg_major}"
fi
echo "PASS: $pg_version ($PG_CONFIG)"

echo "==== 2. 取源码 ===="
git clone --quiet --depth=1 https://github.com/pgvector/pgvector.git "$SRC_DIR"
cd "$SRC_DIR"
commit="$(git rev-parse --short HEAD)"
ext_version="$(sed -n 's/^EXTVERSION = //p' Makefile | head -n 1)"
echo "PASS: source ready ext_version=${ext_version} commit=${commit}"
printf 'commit=%s\n' "$commit" >"$LOG_DIR/revision.txt"

echo "==== 3. 编译：make ===="
build_log="$LOG_DIR/make-build.log"
# runner 的 PostgreSQL 16 由 PGDG 启用 LLVM JIT 编译，PGXS 会额外调用
# /usr/bin/clang-19 生成 .bc bitcode，但 runner 未安装 clang-19；关闭可选
# bitcode 生成（不影响 vector.so 与扩展功能）。
if ! make PG_CONFIG="$PG_CONFIG" with_llvm=no -j"$(nproc)" >"$build_log" 2>&1; then
  tail -n 120 "$build_log"
  echo "FATAL: pgvector 编译失败（make）" >&2
  exit 1
fi
tail -n 10 "$build_log" || true

echo "==== 4. 安装并验证 ===="
if ! sudo make PG_CONFIG="$PG_CONFIG" with_llvm=no install >"$LOG_DIR/make-install.log" 2>&1; then
  tail -n 80 "$LOG_DIR/make-install.log"
  echo "FATAL: pgvector make install 失败" >&2
  exit 1
fi

pg_data="$WORK_DIR/pgdata"
pg_sock="$WORK_DIR/sock"
mkdir -p "$pg_sock"
"$pg_bindir/initdb" -D "$pg_data" -U postgres --auth=trust --no-locale >"$LOG_DIR/initdb.log" 2>&1
started=0
stop_pg() {
  if [ "$started" = 1 ]; then
    "$pg_bindir/pg_ctl" -D "$pg_data" -m immediate stop >/dev/null 2>&1 || true
  fi
}
trap stop_pg EXIT
if ! "$pg_bindir/pg_ctl" -D "$pg_data" -l "$LOG_DIR/postgres.log" -o "-p 55432 -k $pg_sock" start >"$LOG_DIR/pg-start.log" 2>&1; then
  cat "$LOG_DIR/pg-start.log" "$LOG_DIR/postgres.log" 2>/dev/null || true
  echo "FATAL: 临时 PostgreSQL 启动失败" >&2
  exit 1
fi
started=1
psql_log="$LOG_DIR/psql-test.log"
if ! "$pg_bindir/psql" -h "$pg_sock" -p 55432 -U postgres -d postgres -v ON_ERROR_STOP=1 -c "CREATE EXTENSION vector;" -c "SELECT '[1,2,3]'::vector <-> '[3,2,1]' AS l2_dist;" >"$psql_log" 2>&1; then
  cat "$psql_log"
  echo "FATAL: pgvector 扩展 SQL 测试失败" >&2
  exit 1
fi
cat "$psql_log"
grep -q '2.828427' "$psql_log" || { echo "FATAL: 向量距离结果异常" >&2; exit 1; }
stop_pg
started=0
echo "PASS: CREATE EXTENSION vector 与距离查询通过"

echo "==== 5. 归档 ===="
pkglibdir="$("$PG_CONFIG" --pkglibdir)"
sharedir="$("$PG_CONFIG" --sharedir)"
mkdir -p "$ART_DIR/extension"
cp "$pkglibdir/vector.so" "$ART_DIR/vector.so"
cp "$sharedir/extension/vector.control" "$ART_DIR/extension/"
cp "$sharedir/extension/vector--"*.sql "$ART_DIR/extension/"
cp "$LOG_DIR/revision.txt" "$ART_DIR/revision.txt"
{
  echo "project=pgvector/pgvector"
  echo "version=${ext_version}"
  echo "commit=${commit}"
  echo "os=linux"
  echo "arch=$(uname -m)"
  echo "postgres=${pg_version}"
  echo "pg_major=${pg_major}"
  echo "built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} >"$ART_DIR/build-info.txt"
cp "$psql_log" "$ART_DIR/psql-test.log"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
ls -lh "$ART_DIR" "$ART_DIR/extension"
echo "PASS: pgvector 源码编译完成"
