#!/usr/bin/env bash
# microsoft/CodeBERT（含 CodeBERT / CodeReviewer / GraphCodeBERT / UniXcoder / LongCoder）
# Linux x86_64 源码编译校验。上游是研究代码集合，没有统一 setup.py / pyproject.toml，
# 因此用 Python 官方 compileall 将全部 .py 编译为 .pyc 字节码，打包源码（含 __pycache__）
# 为 tar.gz，并校验字节码可被 Python 重新加载。
set -euo pipefail

NAME='codebert'
REPO_URL='https://github.com/microsoft/CodeBERT.git'
BRANCH='master'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/CodeBERT"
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
run compileall python3 -m compileall -q -f .
PY_COUNT="$(find . -name '*.py' -not -path './.git/*' | wc -l)"
PYC_COUNT="$(find . -name '*.pyc' -not -path './.git/*' | wc -l)"
log "py_files=${PY_COUNT} pyc_files=${PYC_COUNT}"
[ "$PY_COUNT" -gt 0 ] || die "未找到 .py 文件"
[ "$PYC_COUNT" -ge "$PY_COUNT" ] || die "pyc 数量少于 py：${PYC_COUNT} < ${PY_COUNT}"

echo "==== 3. 冒烟测试（按 pyc 头部重新解析） ===="
cat > "$WORK_DIR/smoke.py" <<'PY'
import importlib.util
import os
import marshal

pyc_files = []
for root, dirs, files in os.walk("."):
    if ".git" in root.split(os.sep):
        continue
    for name in files:
        if name.endswith(".pyc"):
            pyc_files.append(os.path.join(root, name))
print("pyc_files", len(pyc_files))
assert len(pyc_files) > 0
loaded = 0
for path in pyc_files:
    data = open(path, "rb").read()
    assert data[:4] == importlib.util.MAGIC_NUMBER, path
    marshal.loads(data[16:])
    loaded += 1
print("parsed_pyc", loaded)
print("PASS: CodeBERT compileall bytecode smoke")
PY
run smoke python3 "$WORK_DIR/smoke.py"

echo "==== 4. 收集产物 ===="
run archive tar --exclude-vcs --exclude='*.zip' --exclude='*.so' --exclude='*.pdf' --exclude='*.bin' --exclude='*.jsonl' -czf "$ART_DIR/${NAME}-source-pyc.tar.gz" -C "$SRC_DIR" .
cp "$LOG_DIR/smoke.log" "$ART_DIR/smoke.log"
cat > "$ART_DIR/VERSION.txt" <<EOF
project=microsoft/CodeBERT
repo=${REPO_URL}
ref=${BRANCH}
version=${BRANCH}
commit=${COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python=$(python3 --version 2>&1)
build_type=python-compileall-source-tarball
py_files=${PY_COUNT}
pyc_files=${PYC_COUNT}
EOF

echo "==== 5. 归档校验 ===="
[ -n "$(ls -A "$ART_DIR" 2>/dev/null)" ] || die "产物目录为空"
( cd "$ART_DIR" && find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
echo "---- 产物清单 ----"
ls -lh "$ART_DIR" | sed 's/^/  /'
echo "PASS: CodeBERT 源码编译完成（commit=${SHORT_COMMIT} pyc=${PYC_COUNT}）"
