#!/bin/bash
set -euo pipefail

NAME='3ddfa_v2'
REPO_URL='https://github.com/cleardusk/3DDFA_V2.git'
WORK_DIR="${REPOSITORY_ROOT:-$PWD}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

echo "==== 1. 取源码 ===="
REF="${REF_OVERRIDE:-}"
if [ -z "$REF" ]; then
  REF="$(git ls-remote --symref "$REPO_URL" HEAD 2>/dev/null | awk '/^ref:/{print $2}' | sed 's#refs/heads/##')"
  [ -n "$REF" ] || REF=main
fi
log "ref=$REF"
git -c core.autocrlf=false clone --quiet --depth=1  --branch "$REF" "$REPO_URL" "$SRC_DIR" || die "git clone 失败：$REPO_URL @ $REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "commit=$COMMIT"
echo "==== 2. 安装构建依赖 ===="
sudo apt-get update -qq
sudo apt-get install -y -qq build-essential gcc
python3 -m pip install --quiet --upgrade pip
python3 -m pip install --quiet cython numpy
echo "==== 3. 编译 Cython / C 扩展（上游 build.sh） ===="
bash build.sh
echo "==== 4. 收集产物 ===="
mkdir -p "$ART_DIR/3ddfa_v2_ext"
find FaceBoxes Sim3DR utils/asset -name '*.so' -exec cp {} "$ART_DIR/3ddfa_v2_ext/" \;
find FaceBoxes Sim3DR utils/asset -name '*.so' -print
cp FaceBoxes/utils/build_cpu_nms.py "$ART_DIR/3ddfa_v2_ext/" 2>/dev/null || true
ls -la "$ART_DIR/3ddfa_v2_ext"

echo "==== 5. 归档 ===="
[ -n "$(ls -A "$ART_DIR" 2>/dev/null)" ] || die "产物目录为空"
cat > "$ART_DIR/VERSION.txt" <<EOF
project=cleardusk/3DDFA_V2
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
( cd "$ART_DIR" && find . -maxdepth 2 -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
echo "---- 产物清单 ----"
ls -lh "$ART_DIR" | sed 's/^/  /'
echo "PASS: 3ddfa_v2 构建完成（ref=${REF} commit=${COMMIT}）"