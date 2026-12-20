#!/usr/bin/env bash
#
# TGI（huggingface/text-generation-inference，Rust 推理路由/启动器/压测工具）Linux x86_64 源码编译。
# 上游 rust-toolchain.toml 固定 Rust 1.85.1（由 workflow 预先安装），workspace 默认 profile
# release-opt 为 fat LTO + codegen-units=1；冷编译耗时/内存过高，这里用环境变量覆盖为
# thin LTO + 16 codegen units + jobs=3，只构建 4 个默认成员二进制：
#   text-generation-router（backends/v3）、text-generation-router-v2（backends/v2）、
#   text-generation-launcher、text-generation-benchmark。
# 自动解析最新稳定 tag（排除 rc/beta/alpha），执行 --version/--help 冒烟并归档。
set -euo pipefail

WORK_DIR="$(pwd)/_tgi_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/tgi"
TARGET_DIR="$WORK_DIR/target"
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release | sed -n '1p' | tr -d '"'
nproc
free -h
df -h /
if [ -d "$HOME/.cargo/bin" ]; then
  export PATH="$HOME/.cargo/bin:$PATH"
fi
if ! command -v cargo >/dev/null 2>&1; then
  echo "FATAL: 未找到 cargo，workflow 需先通过 dtolnay/rust-toolchain 安装 Rust 1.85.1" >&2
  exit 1
fi
rustc --version
cargo --version

echo "==== 1. 安装构建依赖 ===="
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends \
  ca-certificates curl git unzip \
  build-essential pkg-config cmake \
  libssl-dev python3 python3-dev python3-venv \
  clang libclang-dev lld autoconf automake libtool \
  protobuf-compiler
sudo apt-get clean
gcc --version | sed -n '1p'
python3 --version
if ! command -v protoc >/dev/null 2>&1; then
  echo "INFO: apt 未提供 protoc，下载 protoc 21.12"
  PROTOC_ZIP="protoc-21.12-linux-x86_64.zip"
  curl -fsSL -o "$WORK_DIR/$PROTOC_ZIP" \
    "https://github.com/protocolbuffers/protobuf/releases/download/v21.12/$PROTOC_ZIP"
  unzip -qo "$WORK_DIR/$PROTOC_ZIP" -d "$WORK_DIR/protoc"
  export PATH="$WORK_DIR/protoc/bin:$PATH"
  export PROTOC="$WORK_DIR/protoc/bin/protoc"
  export PROTOC_INCLUDE="$WORK_DIR/protoc/include"
fi
protoc --version

echo "==== 2. 解析最新稳定版本并取源码 ===="
stable_tag="$(git ls-remote --tags --refs https://github.com/huggingface/text-generation-inference.git 'v*' \
  | awk '{print $2}' | sed 's#refs/tags/##' \
  | grep -E '^v[0-9]+(\.[0-9]+)+$' | sort -V | tail -n 1 || true)"
if [ -n "$stable_tag" ]; then
  echo "INFO: 最新稳定 tag=${stable_tag}"
  git clone --quiet --depth=1 --branch "$stable_tag" https://github.com/huggingface/text-generation-inference.git "$SRC_DIR"
else
  echo "WARN: 未解析到稳定 tag，回退到默认分支"
  git clone --quiet --depth=1 https://github.com/huggingface/text-generation-inference.git "$SRC_DIR"
fi
cd "$SRC_DIR"
commit="$(git rev-parse --short HEAD)"
if [ -n "$stable_tag" ]; then
  version="$stable_tag"
else
  version="$(git describe --tags --always 2>/dev/null || echo "$commit")"
fi
echo "PASS: source ready version=${version} commit=${commit}"
printf 'commit=%s\n' "$commit" >"$LOG_DIR/revision.txt"
printf '%s\n' "$version" >"$LOG_DIR/version.txt"
cat rust-toolchain.toml || true

echo "==== 3. 编译 4 个 Rust 二进制（release-opt）===="
export CARGO_TARGET_DIR="$TARGET_DIR"
export CARGO_PROFILE_RELEASE_OPT_LTO="thin"
export CARGO_PROFILE_RELEASE_OPT_CODEGEN_UNITS="16"
export CARGO_BUILD_JOBS="${TGI_JOBS:-3}"
export CARGO_INCREMENTAL=0
export PYO3_PYTHON="$(command -v python3)"
export CARGO_NET_RETRY=5
echo "PASS: jobs=${CARGO_BUILD_JOBS}, lto=${CARGO_PROFILE_RELEASE_OPT_LTO}, codegen-units=${CARGO_PROFILE_RELEASE_OPT_CODEGEN_UNITS}"
build_log="$LOG_DIR/tgi-build.log"
build_start="$(date -u +%s)"
set +e
cargo build --locked --profile release-opt \
  -p text-generation-router-v2 \
  -p text-generation-router-v3 \
  -p text-generation-launcher \
  -p text-generation-benchmark \
  >"$build_log" 2>&1
build_rc=$?
set -e
build_end="$(date -u +%s)"
echo "INFO: cargo build exit=${build_rc} elapsed=$((build_end - build_start))s"
df -h /
free -h
if [ "$build_rc" -ne 0 ]; then
  tail -n 250 "$build_log"
  echo "FATAL: TGI cargo build 失败（exit=${build_rc}）" >&2
  exit "$build_rc"
fi
tail -n 30 "$build_log" || true

BIN_DIR="$TARGET_DIR/release-opt"
bins=(text-generation-router text-generation-router-v2 text-generation-launcher text-generation-benchmark)
for name in "${bins[@]}"; do
  if [ ! -x "$BIN_DIR/$name" ]; then
    echo "FATAL: 未生成二进制 $BIN_DIR/$name" >&2
    find "$BIN_DIR" -maxdepth 1 -type f -printf '%f %s bytes\n' | sed -n '1,80p' || true
    exit 1
  fi
done

echo "==== 4. 产物冒烟 ===="
for name in "${bins[@]}"; do
  bin="$BIN_DIR/$name"
  smoke_log="$LOG_DIR/${name}-smoke.log"
  if [ "$name" = "text-generation-benchmark" ]; then
    set +e
    "$bin" --help >"$smoke_log" 2>&1
    rc=$?
    set -e
  else
    set +e
    "$bin" --version >"$smoke_log" 2>&1
    rc=$?
    set -e
  fi
  if [ "$rc" -ne 0 ]; then
    cat "$smoke_log"
    echo "FATAL: $name 冒烟失败（exit=${rc}）" >&2
    exit "$rc"
  fi
  echo "--- $name ($(stat -c '%s' "$bin") bytes) ---"
  sed -n '1,8p' "$smoke_log"
  if ! ldd "$bin" >"$LOG_DIR/${name}-ldd.log" 2>&1; then
    cat "$LOG_DIR/${name}-ldd.log"
    echo "FATAL: $name ldd 失败" >&2
    exit 1
  fi
  if grep -q 'not found' "$LOG_DIR/${name}-ldd.log"; then
    cat "$LOG_DIR/${name}-ldd.log"
    echo "FATAL: $name 存在缺失动态库" >&2
    exit 1
  fi
  echo "PASS: $name 动态链接与入口执行正常"
done

echo "==== 5. 归档 ===="
pkg_name="tgi-${version}-linux-x86_64.tar.gz"
pkg="$ART_DIR/$pkg_name"
tar -C "$BIN_DIR" -czf "$pkg" "${bins[@]}"
cp "$LOG_DIR/revision.txt" "$ART_DIR/revision.txt"
printf '%s\n' "$version" >"$ART_DIR/version.txt"
{
  echo "project=huggingface/text-generation-inference"
  echo "version=${version}"
  echo "commit=${commit}"
  echo "os=linux"
  echo "arch=$(uname -m)"
  echo "scope=Rust binaries only (router v2/v3, launcher, benchmark); Python server package not bundled"
  echo "rustc=$(rustc --version)"
  echo "cargo=$(cargo --version)"
  echo "protoc=$(protoc --version)"
  echo "python=$(python3 --version)"
  echo "profile=release-opt (override: lto=thin, codegen-units=${CARGO_PROFILE_RELEASE_OPT_CODEGEN_UNITS})"
  echo "jobs=${CARGO_BUILD_JOBS}"
  echo "binaries=${bins[*]}"
  echo "build_seconds=$((build_end - build_start))"
  echo "built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum -- "$pkg_name" version.txt revision.txt build-info.txt > sha256sums.txt )
ls -lh "$ART_DIR"
du -sh "$ART_DIR"
echo "PASS: TGI 源码编译完成"
