#!/bin/bash
# AppAgent（腾讯 TencentQQGYLab/AppAgent）Linux latest 构建脚本。
#
# 上游是纯 Python 自动化 Agent 脚本（run.py / learn.py + scripts/），没有自带
# pyproject.toml / setup.py / tag。构建流程：
#   1. 按上游 requirements.txt 在隔离 venv 安装依赖；
#   2. python -m compileall 编译全部源代码验证语法；
#   3. 导入脚本模块并逐个执行 CLI --help 冒烟；
#   4. 用 git archive 打包完整源码归档并生成校验清单。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='app_agent'
REPO_URL="${APP_AGENT_REPO_URL:-https://github.com/TencentQQGYLab/AppAgent.git}"
REF="${APP_AGENT_REF:-main}"
WORK_DIR="${REPOSITORY_ROOT:-$TOP_DIR}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"
VENV_DIR="$WORK_DIR/venv"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. host ===="
uname -a || true
python3 --version
git --version
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
df -h / | sed -n '1,2p' || true

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

echo "==== 1. clone source ===="
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$REF" "$REPO_URL" "$SRC_DIR" \
  || die "git clone failed: $REPO_URL @ $REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT="${COMMIT:0:12}"
VERSION="$SHORT"
log "ref=$REF commit=$COMMIT version=$VERSION"

for f in run.py learn.py config.yaml requirements.txt scripts/self_explorer.py scripts/task_executor.py; do
  [ -f "$f" ] || die "missing expected upstream file: $f"
done
[ -f scripts/__init__.py ] || die "missing scripts/__init__.py"

echo "==== 2. install requirements in isolated venv ===="
python3 -m venv "$VENV_DIR" || die "venv creation failed"
VENV_PY="$VENV_DIR/bin/python"
"$VENV_PY" -m pip install --quiet --disable-pip-version-check --upgrade pip \
  || die "venv pip upgrade failed"
set +e
"$VENV_PY" -m pip install --disable-pip-version-check -r requirements.txt >"$LOG_DIR/pip_install.log" 2>&1
rc=$?
set -e
tail -n 50 "$LOG_DIR/pip_install.log" | sed 's/^/  /'
[ "$rc" -eq 0 ] || { cat "$LOG_DIR/pip_install.log"; die "pip install -r requirements.txt failed (rc=$rc)"; }

if ! "$VENV_PY" -c "import cv2, pyshine, dashscope, yaml, requests, colorama" >/dev/null 2>&1; then
  log "native import preflight failed; installing OpenCV headless OS libraries"
  sudo apt-get update -qq || true
  sudo apt-get install -y -qq libgl1 libglib2.0-0 >"$LOG_DIR/apt_libs.log" 2>&1 \
    || sudo apt-get install -y -qq libgl1 libglib2.0-0t64 >>"$LOG_DIR/apt_libs.log" 2>&1 \
    || { cat "$LOG_DIR/apt_libs.log"; die "failed to install OpenCV runtime libraries"; }
fi
"$VENV_PY" -c "import cv2, pyshine, dashscope, yaml, requests, colorama; print('cv2', cv2.__version__); print('dashscope', dashscope.__version__)" \
  >"$LOG_DIR/dependency_imports.log" 2>&1 \
  || { cat "$LOG_DIR/dependency_imports.log"; die "dependency import check failed"; }
cat "$LOG_DIR/dependency_imports.log" | sed 's/^/  /'
"$VENV_PY" -m pip freeze >"$LOG_DIR/pip_freeze.txt"

echo "==== 3. compileall source tree ===="
set +e
"$VENV_PY" -m compileall -q -f \
  "$SRC_DIR/run.py" "$SRC_DIR/learn.py" "$SRC_DIR/scripts" >"$LOG_DIR/compileall.log" 2>&1
rc=$?
set -e
[ "$rc" -eq 0 ] || { cat "$LOG_DIR/compileall.log"; die "python -m compileall failed (rc=$rc)"; }
PYC_COUNT="$(find "$SRC_DIR" -type f -name '*.pyc' | wc -l | tr -d ' ')"
[ "$PYC_COUNT" -ge 10 ] || die "only $PYC_COUNT .pyc files generated (expected >=10)"
echo "PASS: compileall generated $PYC_COUNT bytecode files" | tee -a "$LOG_DIR/compileall.log" | sed 's/^/  /'

echo "==== 4. module import smoke ===="
set +e
( cd "$SRC_DIR" && "$VENV_PY" - >"$LOG_DIR/import_smoke.log" 2>&1 <<'PY'
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path("scripts").resolve()))
import and_controller
import config
import model
import prompts
import utils

cfg = config.load_config("config.yaml")
assert isinstance(cfg, dict)
assert cfg.get("MODEL") in ("OpenAI", "Qwen"), cfg.get("MODEL")
assert hasattr(and_controller, "AndroidController")
assert hasattr(and_controller, "AndroidElement")
assert hasattr(model, "OpenAIModel") and hasattr(model, "QwenModel")
assert hasattr(utils, "print_with_color") and hasattr(utils, "draw_bbox_multi")
assert hasattr(prompts, "tap_doc_template")
print("PASS: imported config/prompts/utils/model/and_controller; MODEL=" + str(cfg.get("MODEL")))
PY
)
rc=$?
set -e
cat "$LOG_DIR/import_smoke.log" | sed 's/^/  /'
[ "$rc" -eq 0 ] || { cat "$LOG_DIR/import_smoke.log"; die "module import smoke failed (rc=$rc)"; }
grep -q '^PASS: imported config/prompts/utils/model/and_controller' "$LOG_DIR/import_smoke.log" || die "import smoke marker missing"

echo "==== 5. CLI --help smoke for every entry script ===="
: >"$LOG_DIR/cli_help_smoke.log"
for script in run.py learn.py scripts/self_explorer.py scripts/step_recorder.py scripts/task_executor.py scripts/document_generation.py; do
  {
    echo "### $script --help"
    set +e
    out="$( cd "$SRC_DIR" && "$VENV_PY" "$script" --help 2>&1 )"
    rc=$?
    set -e
    printf '%s\n' "$out"
    echo "### rc=$rc"
    [ "$rc" -eq 0 ] || { echo "FATAL: $script --help failed (rc=$rc)"; exit 1; }
    printf '%s\n' "$out" | grep -q '^usage: ' || { echo "FATAL: $script --help missing usage line"; exit 1; }
  } >>"$LOG_DIR/cli_help_smoke.log" 2>&1 || { cat "$LOG_DIR/cli_help_smoke.log"; die "CLI --help smoke failed for $script"; }
done
grep -c '^### rc=0$' "$LOG_DIR/cli_help_smoke.log" | grep -qx '6' || die "expected 6 successful --help runs"
log "PASS: all 6 CLI entry scripts exited 0 on --help"
tail -n 20 "$LOG_DIR/cli_help_smoke.log" | sed 's/^/  /'

echo "==== 6. archive source release ===="
SOURCE_ARCHIVE="$ART_DIR/AppAgent-${VERSION}-source.tar.gz"
git archive --format=tar.gz --prefix="AppAgent-${VERSION}/" -o "$SOURCE_ARCHIVE" HEAD \
  || die "git archive failed"
tar -tzf "$SOURCE_ARCHIVE" >"$LOG_DIR/source_filelist.txt"
for must in \
  'AppAgent-'"${VERSION}"'/run.py' \
  'AppAgent-'"${VERSION}"'/learn.py' \
  'AppAgent-'"${VERSION}"'/config.yaml' \
  'AppAgent-'"${VERSION}"'/requirements.txt' \
  'AppAgent-'"${VERSION}"'/scripts/self_explorer.py' \
  'AppAgent-'"${VERSION}"'/scripts/task_executor.py' \
  'AppAgent-'"${VERSION}"'/scripts/model.py'; do
  grep -Fxq "$must" "$LOG_DIR/source_filelist.txt" || die "source archive missing $must"
done
log "source archive=$(basename "$SOURCE_ARCHIVE") size=$(stat -c%s "$SOURCE_ARCHIVE") files=$(wc -l <"$LOG_DIR/source_filelist.txt" | tr -d ' ')"

echo "==== 7. collect artifacts ===="
cp "$SOURCE_ARCHIVE" "$ART_DIR/"
cp "$LOG_DIR/pip_install.log" "$LOG_DIR/dependency_imports.log" "$LOG_DIR/pip_freeze.txt" \
   "$LOG_DIR/compileall.log" "$LOG_DIR/import_smoke.log" "$LOG_DIR/cli_help_smoke.log" \
   "$LOG_DIR/source_filelist.txt" "$ART_DIR/"
cat >"$ART_DIR/build-info.txt" <<EOF
project=TencentQQGYLab/AppAgent
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
version=${VERSION}
build_system=upstream pure-Python scripts (no packaging metadata); isolated venv + requirements.txt + python -m compileall
artifact_source=AppAgent-${VERSION}-source.tar.gz
requirements_file=requirements.txt
python_files_compiled=$(find "$SRC_DIR/scripts" -maxdepth 1 -type f -name '*.py' | wc -l | tr -d ' ') scripts + run.py/learn.py
bytecode_files=${PYC_COUNT}
smoke=module import smoke (config/prompts/utils/model/and_controller) + 6 CLI --help runs passed
python=$(python3 --version 2>&1)
os=$(uname -s) arch=$(uname -m)
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
cp "$ART_DIR/build-info.txt" "$ART_DIR/VERSION.txt"
(
  cd "$ART_DIR"
  find . -maxdepth 1 -type f ! -name sha256sums.txt ! -name SHA256SUMS.txt -printf '%f\n' | sort | xargs sha256sum >sha256sums.txt
)
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
du -sh "$ART_DIR" | sed 's/^/  /'
echo "PASS: AppAgent ${VERSION} dependencies, compileall, imports and CLI smoke passed (commit=${COMMIT})"
