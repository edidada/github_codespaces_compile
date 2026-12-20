#!/usr/bin/env bash
#
# Milvus（milvus-io/milvus，Go + C++ 向量数据库）Linux x86_64 源码编译。
# 上游构建入口：make build-cpp mode=Release（生成 proto + Conan 依赖 +
# C++ core/Knowhere/Milvus-Storage/Tantivy）+ make build-go（生成 bin/milvus）。
# 参考上游 try-build.yml（ubuntu-24.04 / gcc-13 / jobs=2 约 253-285 分钟）；
# 这里清理磁盘并加 8G swap，用 jobs=3 并给足 360 分钟超时。
set -euo pipefail

WORK_DIR="$(pwd)/_milvus_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/milvus"
TOOLS_DIR="$WORK_DIR/tools"
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$TOOLS_DIR"

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release | sed -n '1p' | tr -d '"'
nproc
free -h
df -h /

echo "==== 1. 安装构建依赖 ===="
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends \
  ca-certificates curl wget git make ninja-build ccache \
  gcc g++ g++-13 gcc-13 gfortran \
  libssl-dev zlib1g-dev zip unzip libtool m4 autoconf automake \
  pkg-config uuid-dev libaio-dev libclang-dev protobuf-compiler \
  python3 python3-pip python3-venv
sudo apt-get clean

echo "---- 安装 CMake 3.31.8（Milvus 要求 >= 3.26）----"
arch="$(uname -m)"
wget -qO- "https://cmake.org/files/v3.31/cmake-3.31.8-linux-${arch}.tar.gz" \
  | sudo tar --strip-components=1 -xz -C /usr/local
cmake --version | sed -n '1p'
gcc --version | sed -n '1p'
g++ --version | sed -n '1p'
go version
rustc --version
cargo --version

echo "==== 2. 安装 Conan 2.25.1（独立 venv）===="
python3 -m venv "$TOOLS_DIR/conan-venv"
"$TOOLS_DIR/conan-venv/bin/pip" install --quiet --disable-pip-version-check "conan==2.25.1"
export PATH="$TOOLS_DIR/conan-venv/bin:$HOME/.cargo/bin:$PATH"
conan --version

echo "==== 3. 取源码 ===="
git clone --quiet --depth=1 https://github.com/milvus-io/milvus.git "$SRC_DIR"
cd "$SRC_DIR"
commit="$(git rev-parse --short HEAD)"
version="$(git describe --tags --always 2>/dev/null || echo "$commit")"
echo "PASS: source ready version=${version} commit=${commit}"
printf 'commit=%s\n' "$commit" >"$LOG_DIR/revision.txt"

echo "==== 4. 编译 C++ 核心：make build-cpp mode=Release ===="
export jobs="${MILVUS_JOBS:-3}"
export CONAN_EXTRA="-c tools.build:jobs=${jobs}"
export CONAN_REQUIRED_VERSION="2.25.1"
export CMAKE_POLICY_VERSION_MINIMUM="3.5"
export TANTIVY_ANALYZER_REMOTE_TLS="ON"
echo "PASS: jobs=${jobs}, CONAN_EXTRA=${CONAN_EXTRA}"
cpp_start="$(date -u +%s)"
cpp_log="$LOG_DIR/milvus-build-cpp.log"
set +e
make build-cpp mode=Release >"$cpp_log" 2>&1
cpp_rc=$?
set -e
cpp_end="$(date -u +%s)"
echo "INFO: build-cpp exit=${cpp_rc} elapsed=$((cpp_end - cpp_start))s"
df -h /
free -h
if [ "$cpp_rc" -ne 0 ]; then
  tail -n 200 "$cpp_log"
  echo "FATAL: Milvus build-cpp 失败（exit=${cpp_rc}）" >&2
  exit "$cpp_rc"
fi
tail -n 20 "$cpp_log" || true

echo "==== 5. 编译 Go 服务：make build-go ===="
go_start="$(date -u +%s)"
go_log="$LOG_DIR/milvus-build-go.log"
set +e
make build-go >"$go_log" 2>&1
go_rc=$?
set -e
go_end="$(date -u +%s)"
echo "INFO: build-go exit=${go_rc} elapsed=$((go_end - go_start))s"
df -h /
if [ "$go_rc" -ne 0 ]; then
  tail -n 200 "$go_log"
  echo "FATAL: Milvus build-go 失败（exit=${go_rc}）" >&2
  exit "$go_rc"
fi
tail -n 20 "$go_log" || true

bin="$SRC_DIR/bin/milvus"
[ -x "$bin" ] || { echo "FATAL: 未生成 bin/milvus" >&2; exit 1; }

echo "==== 6. 产物验活 ===="
# bin/milvus 的包级 init（internal/kv/tikv）会读取 queryNode 本地存储路径，
# 默认 /var/lib/milvus/data 普通 runner 用户无法创建，进程会在打印 usage 前
# 直接 Fatal。这里把本地存储指到工作目录，并用 LOCAL_STORAGE_SIZE 跳过磁盘
# 容量探测（两者都是 Milvus 支持的环境变量覆盖方式）。
export LOCAL_STORAGE_PATH="$WORK_DIR/local-storage"
export LOCAL_STORAGE_SIZE=100
mkdir -p "$LOCAL_STORAGE_PATH"
smoke_log="$LOG_DIR/milvus-smoke.log"
if ! bash -c 'set +u; source scripts/setenv.sh && ./bin/milvus' >"$smoke_log" 2>&1; then
  cat "$smoke_log"
  echo "FATAL: bin/milvus 启动失败（缺少动态库或链接异常）" >&2
  exit 1
fi
head -n 20 "$smoke_log"
if ! grep -q 'Usage:' "$smoke_log"; then
  cat "$smoke_log"
  echo "FATAL: bin/milvus 未输出预期 Usage 信息" >&2
  exit 1
fi
echo "PASS: bin/milvus 动态链接与入口执行正常"
ls -lh "$bin"
ldd "$bin" | sed -n '1,40p' || true

echo "==== 7. 归档 ===="
cp "$bin" "$ART_DIR/milvus"
cp "$LOG_DIR/revision.txt" "$ART_DIR/revision.txt"
printf '%s\n' "$version" >"$ART_DIR/version.txt"
{
  echo "project=milvus-io/milvus"
  echo "version=${version}"
  echo "commit=${commit}"
  echo "os=linux"
  echo "arch=$(uname -m)"
  echo "go=$(go version)"
  echo "rust=$(rustc --version)"
  echo "gcc=$(gcc --version | sed -n '1p')"
  echo "cmake=$(cmake --version | sed -n '1p')"
  echo "conan=$(conan --version | sed -n '1p')"
  echo "jobs=${jobs}"
  echo "build_cpp_seconds=$((cpp_end - cpp_start))"
  echo "build_go_seconds=$((go_end - go_start))"
  echo "built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum -- milvus version.txt revision.txt build-info.txt > sha256sums.txt )
ls -lh "$ART_DIR"
du -sh "$ART_DIR"
echo "PASS: Milvus 源码编译完成"
