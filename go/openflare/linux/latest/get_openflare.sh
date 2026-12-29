#!/usr/bin/env bash
# OpenFlare（Rain-kl/OpenFlare）Linux x86_64 源码编译。
# 组成：
#   1. Next.js 前端静态导出（pnpm build:embed）并嵌入 Go 后端（embed_frontend）
#   2. Go 构建 openflare-server（含内嵌前端）与 openflare CLI
#   3. Rust 构建 openflare-edge / openflare-dns / openflared / openflare-compute
# 产物：openflare-<version>_linux_x86_64.tar.gz（全部二进制 + LICENSE/README/配置样例/SHA256SUMS）
set -euo pipefail

NAME='openflare'
REPO_URL='https://github.com/Rain-kl/OpenFlare.git'
BRANCH='main'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/OpenFlare"
STAGE_ROOT="$WORK_DIR/stage"
BUILD_DATE="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
# 四个 Rust 组件复用同一个 Cargo target 目录，减少重复编译与磁盘占用
export CARGO_TARGET_DIR="$WORK_DIR/cargo-target"
export CARGO_PROFILE_RELEASE_STRIP=symbols
export DEBIAN_FRONTEND=noninteractive
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run() {
  local name="$1"; shift
  local logf="$LOG_DIR/${name}.log"
  local start end rc
  start="$(date -u +%s)"
  log "开始 ${name} ..."
  set +e
  "$@" >"$logf" 2>&1
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    echo "---- ${name} 输出末尾（exit=${rc}）----" >&2
    tail -n 300 "$logf" >&2 || true
    die "步骤 ${name} 失败（exit=${rc}）"
  fi
  end="$(date -u +%s)"
  log "PASS: ${name}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
echo "node=$(node --version 2>&1 || true)  pnpm=$(pnpm --version 2>&1 || true)  go=$(go version 2>&1 || true)  rustc=$(rustc --version 2>&1 || true)"

echo "==== 1. 系统依赖 ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends \
  build-essential pkg-config libssl-dev cmake curl ca-certificates

echo "==== 2. 取源码与版本 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=50 --branch "$BRANCH" --tags "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
if [ -n "${OPENFLARE_VERSION:-}" ]; then
  VERSION="$OPENFLARE_VERSION"
else
  VERSION="$(git describe --tags --always --match 'v*' 2>/dev/null || true)"
  [ -n "$VERSION" ] || VERSION="v0.0.0-${SHORT_COMMIT}"
fi
component_version() {
  local pattern="$1" prefix="$2" tag
  tag="$(git describe --tags --abbrev=0 --match "$pattern" 2>/dev/null || true)"
  tag="${tag#"$prefix"}"
  [ -n "$tag" ] || tag='dev'
  printf '%s\n' "$tag"
}
EDGE_VERSION="$(component_version 'edge-v*' 'edge-v')"
DNS_VERSION="$(component_version 'dns-v*' 'dns-v')"
TUNNEL_VERSION="$(component_version 'tunnel-v*' 'tunnel-v')"
COMPUTE_VERSION="$(component_version 'compute-v*' 'compute-v')"
log "PASS: source ready commit=${SHORT_COMMIT} version=${VERSION} edge=${EDGE_VERSION} dns=${DNS_VERSION} tunnel=${TUNNEL_VERSION} compute=${COMPUTE_VERSION}"

echo "==== 3. Go 工具链对齐 go.mod ===="
run go-toolchain sh docker/go-toolchain.sh
run go-version go version

echo "==== 4. 前端构建（Next.js 静态导出） ===="
run frontend-install bash -c 'cd frontend && pnpm install --frozen-lockfile'
run frontend-build bash -c \
  'cd frontend && NEXT_PUBLIC_APP_VERSION="$1" NEXT_PUBLIC_APP_BUILD_DATE="$2" NODE_OPTIONS="--max-old-space-size=8192" pnpm build:embed' \
  _ "$VERSION" "$BUILD_DATE"
run frontend-embed bash -c \
  'rm -rf internal/router/root/dist && mkdir -p internal/router/root && cp -R frontend/out internal/router/root/dist && test -f internal/router/root/dist/index.html'
FRONTEND_FILES="$(find internal/router/root/dist -type f | wc -l)"
log "embedded_frontend_files=${FRONTEND_FILES}"
[ "$FRONTEND_FILES" -gt 0 ] || die "嵌入前端目录为空"

echo "==== 5. Go 后端与 CLI 构建 ===="
run go-mod-download go mod download
run go-build bash -c '
  set -euo pipefail
  export CGO_ENABLED=0 GOOS=linux GOARCH=amd64
  mkdir -p bin
  LDFLAGS="-s -w -X github.com/Rain-kl/OpenFlare/internal/platform/buildinfo.Version=$1 -X github.com/Rain-kl/OpenFlare/internal/platform/buildinfo.BuildTime=$2"
  go build -trimpath -tags embed_frontend,sqlite_modernc -ldflags "$LDFLAGS" -o bin/openflare-server ./cmd/server/main.go
  go build -trimpath -ldflags "$LDFLAGS" -o bin/openflare ./cmd/openflare
' _ "$VERSION" "$BUILD_DATE"
log "go binaries: $(ls -lh bin/openflare-server bin/openflare | tr '\n' ' ')"

echo "==== 6. Rust 组件构建 ===="
run cargo-edge env OPENFLARE_EDGE_VERSION="$EDGE_VERSION" \
  cargo build --manifest-path components/edge/Cargo.toml --release --locked
run cargo-dns env OPENFLARE_DNS_VERSION="$DNS_VERSION" \
  cargo build --manifest-path components/dns/Cargo.toml --release --locked
run cargo-tunnel env OPENFLARE_TUNNEL_VERSION="$TUNNEL_VERSION" \
  cargo build --manifest-path components/tunnel/Cargo.toml --release --locked -p openflared
run cargo-compute env OPENFLARE_COMPUTE_VERSION="$COMPUTE_VERSION" CARGO_PROFILE_RELEASE_STRIP=symbols \
  cargo build --manifest-path components/compute/Cargo.toml --release --locked

for b in openflare-edge openflare-dns openflared openflare-compute; do
  [ -x "$CARGO_TARGET_DIR/release/$b" ] || die "缺少 Rust 产物：$b"
done

echo "==== 7. 冒烟测试 ===="
run smoke bash -c '
  set -euo pipefail
  # 服务端 --version 也会触发 config/persistence 初始化，用内存 SQLite 避免依赖磁盘路径
  export SQLITE_PATH=":memory:"
  expected_server="$1"; expected_edge="$2"; expected_dns="$3"
  expected_tunnel="$4"; expected_compute="$5"
  target="$6/release"
  bindir="bin-smoke"
  mkdir -p "$bindir"
  cp "$target/openflare-edge" "$target/openflare-dns" "$target/openflared" "$target/openflare-compute" "$bindir/"
  chmod +x "$bindir/"* bin/openflare-server bin/openflare
  server_out="$(./bin/openflare-server --version)"
  cli_out="$(./bin/openflare --version)"
  edge_out="$("$bindir/openflare-edge" --version)"
  dns_out="$("$bindir/openflare-dns" --version)"
  tunnel_out="$("$bindir/openflared" --version)"
  compute_out="$("$bindir/openflare-compute" --version)"
  echo "server:  $server_out"
  echo "cli:     $cli_out"
  echo "edge:    $edge_out"
  echo "dns:     $dns_out"
  echo "flared:  $tunnel_out"
  echo "compute: $compute_out"
  grep -Fq -- "$expected_server" <<<"$server_out" || { echo "server version mismatch"; exit 1; }
  grep -Fq -- "$expected_server" <<<"$cli_out" || { echo "cli version mismatch"; exit 1; }
  grep -Fq -- "$expected_edge" <<<"$edge_out" || { echo "edge version mismatch"; exit 1; }
  grep -Fq -- "$expected_dns" <<<"$dns_out" || { echo "dns version mismatch"; exit 1; }
  grep -Fq -- "$expected_tunnel" <<<"$tunnel_out" || { echo "tunnel version mismatch"; exit 1; }
  grep -Fq -- "$expected_compute" <<<"$compute_out" || { echo "compute version mismatch"; exit 1; }
  # 确认前端静态资源确实被 go:embed 进服务端二进制
  grep -aq "index.html" bin/openflare-server || { echo "embedded frontend marker missing"; exit 1; }
  size="$(stat -c%s bin/openflare-server)"
  echo "server_size_bytes=$size"
  [ "$size" -gt 10000000 ] || { echo "server binary too small (embedded frontend missing?)"; exit 1; }
  echo "PASS: OpenFlare server/cli/edge/dns/flared/compute smoke"
' _ "$VERSION" "$EDGE_VERSION" "$DNS_VERSION" "$TUNNEL_VERSION" "$COMPUTE_VERSION" "$CARGO_TARGET_DIR"

echo "==== 8. 收集产物 ===="
PKG_NAME="openflare-${VERSION}_linux_x86_64"
STAGE_DIR="$STAGE_ROOT/$PKG_NAME"
mkdir -p "$STAGE_DIR/bin"
cp bin/openflare-server bin/openflare "$STAGE_DIR/bin/"
cp "$CARGO_TARGET_DIR/release/openflare-edge" "$CARGO_TARGET_DIR/release/openflare-dns" \
   "$CARGO_TARGET_DIR/release/openflared" "$CARGO_TARGET_DIR/release/openflare-compute" "$STAGE_DIR/bin/"
chmod 0755 "$STAGE_DIR/bin/"*
for extra in LICENSE README.md README.zh-CN.md config.example.yaml; do
  [ -e "$extra" ] && cp "$extra" "$STAGE_DIR/"
done
cp "$LOG_DIR/smoke.log" "$STAGE_DIR/BUILD_SMOKE.log"
cat > "$STAGE_DIR/VERSION.txt" <<EOF
project=Rain-kl/OpenFlare
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=${BUILD_DATE}
component_edge_version=${EDGE_VERSION}
component_dns_version=${DNS_VERSION}
component_tunnel_version=${TUNNEL_VERSION}
component_compute_version=${COMPUTE_VERSION}
go=$(go version)
node=$(node --version)
pnpm=$(pnpm --version)
rustc=$(rustc --version)
cargo=$(cargo --version)
frontend_files=${FRONTEND_FILES}
build_tags=embed_frontend,sqlite_modernc
EOF
( cd "$STAGE_DIR" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS )
run archive tar -C "$STAGE_ROOT" -czf "$ART_DIR/${PKG_NAME}.tar.gz" "$PKG_NAME"
cp "$STAGE_DIR/VERSION.txt" "$ART_DIR/VERSION.txt"
cp "$LOG_DIR/smoke.log" "$ART_DIR/build-smoke.log"

echo "==== 9. 归档校验 ===="
[ -n "$(ls -A "$ART_DIR" 2>/dev/null)" ] || die "产物目录为空"
tar -tzf "$ART_DIR/${PKG_NAME}.tar.gz" | sed -n '1,40p'
( cd "$ART_DIR" && find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
echo "---- 产物清单 ----"
ls -lh "$ART_DIR" | sed 's/^/  /'
echo "PASS: OpenFlare 源码编译完成（version=${VERSION} commit=${SHORT_COMMIT}）"
