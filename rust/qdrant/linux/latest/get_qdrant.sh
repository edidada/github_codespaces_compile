#!/usr/bin/env bash
#
# Qdrant（qdrant/qdrant，Rust 向量数据库）Linux x86_64 源码编译。
# 上游默认分支 master，Cargo.toml rust-version=1.98（workflow 用 rust 1.100.0）；
# 官方 Dockerfile 构建入口：cargo build --release --bin qdrant（需要 protoc / clang / lld）。
#
# 注：上游 [profile.release] 为 lto="fat" + codegen-units=1，4 核 / 16GB 托管
# runner 上链接内存与耗时风险高；这里用 Cargo env 覆盖为 thin LTO + codegen-units=16
# （仍是 release opt-level=3，不改变功能），并用 lld 链接。产物 target/release/qdrant。
set -euo pipefail

WORK_DIR="$(pwd)/_qdrant_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/qdrant"
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release | sed -n '1p' | tr -d '"'
rustc --version
cargo --version
nproc
df -h / | sed -n '1,2p'

echo "==== 1. 安装构建依赖 ===="
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends \
  clang lld cmake protobuf-compiler libprotobuf-dev pkg-config libunwind-dev ca-certificates

echo "==== 2. 取源码 ===="
git clone --quiet --depth=1 https://github.com/qdrant/qdrant.git "$SRC_DIR"
cd "$SRC_DIR"
commit="$(git rev-parse --short HEAD)"
version="$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -n 1)"
echo "PASS: source ready version=${version} commit=${commit}"
printf 'commit=%s\n' "$commit" >"$LOG_DIR/revision.txt"

echo "==== 3. 编译：cargo build --release --bin qdrant ===="
export CARGO_PROFILE_RELEASE_DEBUG=0
export CARGO_PROFILE_RELEASE_LTO=thin
export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16
export RUSTFLAGS="${RUSTFLAGS:-} -C link-arg=-fuse-ld=lld"
build_log="$LOG_DIR/cargo-build.log"
if ! cargo build --locked --release --bin qdrant >"$build_log" 2>&1; then
  tail -n 120 "$build_log"
  echo "FATAL: Qdrant 编译失败（cargo build --release）" >&2
  exit 1
fi
tail -n 10 "$build_log" || true
df -h / | sed -n '2p'

echo "==== 4. 产物验活 ===="
bin="$SRC_DIR/target/release/qdrant"
[ -x "$bin" ] || { echo "FATAL: 未生成 target/release/qdrant" >&2; exit 1; }
ver_log="$LOG_DIR/qdrant-version.log"
if ! "$bin" --version >"$ver_log" 2>&1; then
  cat "$ver_log"
  echo "FATAL: qdrant --version 执行失败" >&2
  exit 1
fi
version_out="$(cat "$ver_log")"
echo "PASS: $version_out"
printf '%s\n' "$version_out" >"$ART_DIR/version.txt"

echo "==== 5. 归档 ===="
cp "$bin" "$ART_DIR/qdrant"
cp "$LOG_DIR/revision.txt" "$ART_DIR/revision.txt"
{
  echo "project=qdrant/qdrant"
  echo "version=${version}"
  echo "commit=${commit}"
  echo "os=linux"
  echo "arch=$(uname -m)"
  echo "rustc=$(rustc --version)"
  echo "cargo=$(cargo --version)"
  echo "profile=release (CARGO_PROFILE_RELEASE_LTO=thin, CODEGEN_UNITS=16)"
  echo "built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum -- qdrant version.txt build-info.txt revision.txt > sha256sums.txt )
ls -lh "$ART_DIR"
du -sh "$ART_DIR"
echo "PASS: Qdrant 源码编译完成"
