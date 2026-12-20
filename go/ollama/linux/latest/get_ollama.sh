#!/usr/bin/env bash
#
# Ollama（ollama/ollama，Go + C++ llama.cpp）Linux x86_64 本地 CPU 版源码编译。
# 上游根 CMake 的 ollama-local 超级构建：Go 二进制（CGO）+ llama.cpp CPU 后端
# （GGML_CPU_ALL_VARIANTS），再安装为 bin/ollama 与 lib/ollama 运行时载荷。
# Go 由 workflow 预先安装（go.mod 要求 1.26.12）；本脚本安装其余构建依赖，
# 自动解析最新稳定 tag（排除 rc/beta/alpha），执行冒烟并归档 tarball。
set -euo pipefail

WORK_DIR="$(pwd)/_ollama_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/ollama"
BUILD_DIR="$WORK_DIR/build"
STAGE_DIR="$WORK_DIR/stage"
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release | sed -n '1p' | tr -d '"'
nproc
free -h
df -h /
if ! command -v go >/dev/null 2>&1; then
  echo "FATAL: 未找到 go，workflow 需先通过 actions/setup-go 安装 Go 1.26.12" >&2
  exit 1
fi
go version

echo "==== 1. 安装构建依赖 ===="
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends \
  ca-certificates curl git cmake ninja-build build-essential pkg-config
sudo apt-get clean
cmake --version | sed -n '1p'
ninja --version
gcc --version | sed -n '1p'
g++ --version | sed -n '1p'

echo "==== 2. 解析最新稳定版本并取源码 ===="
stable_tag="$(git ls-remote --tags --refs https://github.com/ollama/ollama.git 'v*' \
  | awk '{print $2}' | sed 's#refs/tags/##' \
  | grep -E '^v[0-9]+(\.[0-9]+)+$' | sort -V | tail -n 1 || true)"
if [ -n "$stable_tag" ]; then
  echo "INFO: 最新稳定 tag=${stable_tag}"
  git clone --quiet --depth=1 --branch "$stable_tag" https://github.com/ollama/ollama.git "$SRC_DIR"
else
  echo "WARN: 未解析到稳定 tag，回退到默认分支"
  git clone --quiet --depth=1 https://github.com/ollama/ollama.git "$SRC_DIR"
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
head -n 5 go.mod || true
cat LLAMA_CPP_VERSION || true

echo "==== 3. CMake 配置（ollama-local，CPU）===="
export GOTOOLCHAIN="${GOTOOLCHAIN:-auto}"
export CGO_ENABLED=1
jobs="${OLLAMA_JOBS:-4}"
cfg_log="$LOG_DIR/ollama-configure.log"
cfg_start="$(date -u +%s)"
set +e
cmake -S "$SRC_DIR" -B "$BUILD_DIR" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$STAGE_DIR" \
  -DOLLAMA_VERSION="$version" \
  -DOLLAMA_BUILD_PARALLEL="$jobs" >"$cfg_log" 2>&1
cfg_rc=$?
set -e
cfg_end="$(date -u +%s)"
echo "INFO: configure exit=${cfg_rc} elapsed=$((cfg_end - cfg_start))s"
if [ "$cfg_rc" -ne 0 ]; then
  tail -n 200 "$cfg_log"
  echo "FATAL: Ollama CMake 配置失败（exit=${cfg_rc}）" >&2
  exit "$cfg_rc"
fi
tail -n 20 "$cfg_log" || true

echo "==== 4. 编译 ollama-local ===="
build_log="$LOG_DIR/ollama-build.log"
build_start="$(date -u +%s)"
set +e
cmake --build "$BUILD_DIR" --target ollama-local --parallel "$jobs" >"$build_log" 2>&1
build_rc=$?
set -e
build_end="$(date -u +%s)"
echo "INFO: build exit=${build_rc} elapsed=$((build_end - build_start))s"
df -h /
if [ "$build_rc" -ne 0 ]; then
  tail -n 250 "$build_log"
  echo "FATAL: Ollama ollama-local 编译失败（exit=${build_rc}）" >&2
  exit "$build_rc"
fi
tail -n 30 "$build_log" || true

echo "==== 5. 安装 ollama-local 到 stage ===="
install_log="$LOG_DIR/ollama-install.log"
set +e
cmake --install "$BUILD_DIR" --prefix "$STAGE_DIR" --component ollama-local >"$install_log" 2>&1
install_rc=$?
set -e
if [ "$install_rc" -ne 0 ]; then
  tail -n 200 "$install_log"
  echo "FATAL: Ollama 安装失败（exit=${install_rc}）" >&2
  exit "$install_rc"
fi
tail -n 20 "$install_log" || true
bin="$STAGE_DIR/bin/ollama"
[ -x "$bin" ] || { echo "FATAL: 未生成 stage/bin/ollama" >&2; find "$STAGE_DIR" -maxdepth 4 -type f | sed -n '1,80p'; exit 1; }
[ -d "$STAGE_DIR/lib/ollama" ] || { echo "FATAL: 未生成 stage/lib/ollama 运行时载荷" >&2; find "$STAGE_DIR" -maxdepth 4 | sed -n '1,80p'; exit 1; }
ls -lh "$bin"
find "$STAGE_DIR/lib/ollama" -maxdepth 3 -type f -printf '%p %s bytes\n' | sed -n '1,60p' || true

echo "==== 6. 产物冒烟 ===="
smoke_log="$LOG_DIR/ollama-smoke.log"
set +e
"$bin" --version >"$smoke_log" 2>&1
smoke_rc=$?
set -e
cat "$smoke_log"
if [ "$smoke_rc" -ne 0 ]; then
  echo "FATAL: ollama --version 退出码=${smoke_rc}" >&2
  exit "$smoke_rc"
fi
expected="${version#v}"
if ! grep -q "$expected" "$smoke_log"; then
  echo "FATAL: ollama --version 输出未包含版本号 ${expected}" >&2
  exit 1
fi
echo "PASS: ollama 二进制动态链接与入口执行正常"
file "$bin" || true
ldd "$bin" | sed -n '1,40p' || true

echo "==== 7. 归档 ===="
pkg_name="ollama-${version}-linux-x86_64.tar.gz"
pkg="$ART_DIR/$pkg_name"
tar -C "$STAGE_DIR" -czf "$pkg" bin lib
cp "$LOG_DIR/revision.txt" "$ART_DIR/revision.txt"
printf '%s\n' "$version" >"$ART_DIR/version.txt"
{
  echo "project=ollama/ollama"
  echo "version=${version}"
  echo "commit=${commit}"
  echo "os=linux"
  echo "arch=$(uname -m)"
  echo "scope=ollama-local CPU superbuild (Go binary + llama.cpp CPU backend, no GPU backends)"
  echo "llama_cpp_version=$(tr -d '\r\n' < LLAMA_CPP_VERSION)"
  echo "go=$(go version)"
  echo "gcc=$(gcc --version | sed -n '1p')"
  echo "cmake=$(cmake --version | sed -n '1p')"
  echo "jobs=${jobs}"
  echo "build_seconds=$((build_end - build_start))"
  echo "built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum -- "$pkg_name" version.txt revision.txt build-info.txt > sha256sums.txt )
ls -lh "$ART_DIR"
du -sh "$ART_DIR"
echo "PASS: Ollama 源码编译完成"
