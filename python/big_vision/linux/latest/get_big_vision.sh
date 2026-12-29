#!/usr/bin/env bash
# big_vision（google-research/big_vision）Linux x86_64 源码编译校验。
# 上游没有 setup.py / pyproject.toml（按 README 直接 PYTHONPATH=源码目录 使用），
# 因此这里用 Python 官方 compileall 将全部 .py 编译为 .pyc 字节码，打包完整源码
# （含 __pycache__）为 tar.gz，并做包导入与字节码存在性冒烟校验。
set -euo pipefail

NAME='big_vision'
REPO_URL='https://github.com/google-research/big_vision.git'
BRANCH='main'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/big_vision"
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
    tail -n 250 "$logf" >&2 || true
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
python3 --version

echo "==== 1. 取源码 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
log "PASS: source ready commit=${SHORT_COMMIT}"

echo "==== 2. compileall 字节码编译 ===="
# 上游仓库存在 2 个已知语法错误的研究脚本（vqvae_nyu_depth.py /
# discriminative_classifier_test.py），用 -x 排除后编译其余全部 .py，
# 源码仍完整保留在打包归档中。
run compileall python3 -m compileall -q -f -x 'vqvae_nyu_depth\.py|discriminative_classifier_test\.py' .
PY_COUNT="$(find . -name '*.py' -not -path './.git/*' | wc -l)"
PYC_COUNT="$(find . -name '*.pyc' -not -path './.git/*' | wc -l)"
log "py_files=${PY_COUNT} pyc_files=${PYC_COUNT} upstream_syntax_error_files=2"
[ "$PY_COUNT" -gt 0 ] || die "未找到 .py 文件"
[ "$PYC_COUNT" -ge $((PY_COUNT - 2)) ] || die "pyc 数量不足：${PYC_COUNT} < $((PY_COUNT - 2))"

echo "==== 3. 冒烟测试（导入包 + 校验 pyc） ===="
cat > "$WORK_DIR/smoke.py" <<'PY'
import os
import sys

sys.path.insert(0, os.getcwd())
import big_vision  # noqa: F401

py_files = []
pyc_files = []
for root, dirs, files in os.walk("big_vision"):
    for name in files:
        if name.endswith(".py"):
            py_files.append(name)
        elif name.endswith(".pyc"):
            pyc_files.append(name)
print("package_py", len(py_files), "package_pyc", len(pyc_files))
assert len(py_files) > 0 and len(pyc_files) >= len(py_files) - 2
print("PASS: big_vision compileall bytecode and package import smoke")
PY
run smoke python3 "$WORK_DIR/smoke.py"

echo "==== 4. 收集产物 ===="
run archive tar --exclude-vcs --exclude='*.zip' --exclude='*.csv' --exclude='*.so' --exclude='*.pdf' --exclude='*.png' --exclude='*.jpg' --exclude='*.jpeg' -czf "$ART_DIR/${NAME}-source-pyc.tar.gz" -C "$SRC_DIR" .
cp "$LOG_DIR/smoke.log" "$ART_DIR/smoke.log"
cat > "$ART_DIR/VERSION.txt" <<EOF
project=google-research/big_vision
repo=${REPO_URL}
ref=${BRANCH}
version=${BRANCH}
commit=${COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python=$(python3 --version 2>&1)
build_type=python-compileall-source-tarball
py_files=${PY_COUNT}
pyc_files=${PYC_COUNT}
upstream_syntax_error_files=vqvae_nyu_depth.py,discriminative_classifier_test.py
EOF

echo "==== 5. 归档校验 ===="
[ -n "$(ls -A "$ART_DIR" 2>/dev/null)" ] || die "产物目录为空"
( cd "$ART_DIR" && find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
echo "---- 产物清单 ----"
ls -lh "$ART_DIR" | sed 's/^/  /'
echo "PASS: big_vision 源码编译完成（commit=${SHORT_COMMIT} pyc=${PYC_COUNT}）"
