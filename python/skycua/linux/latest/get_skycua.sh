#!/usr/bin/env bash
# SkyCUA（Accio-org/SkyCUA，实时 Computer-Use GUI Agent）Linux x86_64 Python 源码构建。
# 上游使用 setuptools>=77 / pyproject.toml，提供 skycua 包与 skycua-serve CLI，
# 可选依赖 inference/serve/test 使用 CPU PyTorch + Transformers 运行时。
# 构建流程：
#   1. 克隆 main，从 pyproject.toml 解析版本
#   2. uv build 产出 wheel 与 sdist
#   3. uvx twine check --strict 校验包元数据，检查 wheel 包内容与入口点
#   4. 独立 venv 安装 CPU torch/torchvision、wheel[test]（含 serve/inference 依赖），pip check
#   5. 验证站点包导入、资源文件、skycua-serve --help，并运行上游模型无关 pytest 套件
#   6. 归档 wheel/sdist、冒烟日志、VERSION/COMMIT/sha256sums
set -euo pipefail

NAME='skycua'
REPO_URL='https://github.com/Accio-org/SkyCUA.git'
BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/SkyCUA"
DIST_DIR="$WORK_DIR/dist"
RUN_VENV_DIR="$WORK_DIR/run-venv"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$DIST_DIR"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run() {
    local step="$1"; shift
    local logf="$LOG_DIR/${step}.log"
    local start end rc
    start="$(date -u +%s)"
    log "开始 ${step}: $*"
    set +e
    "$@" >"$logf" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "---- ${step} 失败（exit=${rc}），日志末尾 ----" >&2
        tail -n 260 "$logf" >&2 || true
        die "步骤 ${step} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "PASS: ${step}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
python3 --version
uv --version
git --version
for p in git python3 uv tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 取源码与版本 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(python3 -c "import tomllib; print(tomllib.load(open('pyproject.toml','rb'))['project']['version'])")"
[ -n "$VERSION" ] || die "无法从 pyproject.toml 解析 SkyCUA 版本"
log "version=${VERSION} commit=${SHORT_COMMIT}"

# 上游 pyproject.toml 未声明 readme，twine check --strict 会因缺少
# long_description/long_description_content_type 失败；仅修补本地构建副本元数据。
python3 - <<'PY'
from pathlib import Path

path = Path("pyproject.toml")
text = path.read_text(encoding="utf-8")
if "\nreadme =" not in text and "\nreadme=" not in text:
    if "[project]\n" not in text:
        raise SystemExit("missing [project] table in pyproject.toml")
    text = text.replace(
        "[project]\n",
        "[project]\nreadme = {file = \"README.md\", content-type = \"text/markdown\"}\n",
        1,
    )
    path.write_text(text, encoding="utf-8")
    print("patched pyproject.toml: readme metadata for strict twine check")
PY

echo "==== 2. 构建 wheel 与 sdist ===="
run build uv build --out-dir "$DIST_DIR"
WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name 'skycua-*.whl' | head -n 1)"
SDIST="$(find "$DIST_DIR" -maxdepth 1 -name 'skycua-*.tar.gz' | head -n 1)"
[ -n "$WHEEL" ] && [ -s "$WHEEL" ] || die "缺少 skycua wheel"
[ -n "$SDIST" ] && [ -s "$SDIST" ] || die "缺少 skycua sdist"
log "wheel=$(basename "$WHEEL") sdist=$(basename "$SDIST")"

echo "==== 3. 校验发行包元数据与内容 ===="
run twine-check bash -c 'uvx twine check --strict "$1"/*' _ "$DIST_DIR"
grep -q 'PASSED' "$LOG_DIR/twine-check.log" || { cat "$LOG_DIR/twine-check.log" >&2; die "twine check 未输出 PASSED"; }
run wheel-list python3 -m zipfile -l "$WHEEL"
for path in \
    'skycua/__init__.py' \
    'skycua/serving/server.py' \
    'skycua/serving/launch.py' \
    'skycua/agent_venus_assets/settings.json' \
    'skycua/agent_venus_assets/system.txt' \
    'skycua/agent_venus_assets/tools.json' \
    'skycua/serving/vllm_unified/vllm_overlay/qwen35_fast.py'; do
    grep -q "$path" "$LOG_DIR/wheel-list.log" || die "skycua wheel 缺少 ${path}"
done
grep -q 'skycua-.*\.dist-info/entry_points.txt' "$LOG_DIR/wheel-list.log" || die "skycua wheel 缺少 entry_points.txt"
grep -q 'LICENSE' "$LOG_DIR/wheel-list.log" || die "skycua wheel 缺少 LICENSE"

echo "==== 4. 独立 venv 安装 wheel 与运行依赖 ===="
run create-venv uv venv "$RUN_VENV_DIR" --python "$(command -v python3)"
[ -x "$RUN_VENV_DIR/bin/python" ] || die "uv venv 未创建运行环境"
# 上游 constraints.txt 固定 torchvision==0.29.2，但 PyTorch CPU 索引只有
# 0.29.1+cpu（PyPI 0.29.2 stable-ABI 轮子与 CPU torch 不兼容）；
# 本地约束副本改为 torchvision==0.29.1，其余版本保持上游锁定。
sed 's/^torchvision==0\.29\.2$/torchvision==0.29.1/' "$SRC_DIR/constraints.txt" > "$WORK_DIR/constraints-cpu.txt"
grep -q '^torchvision==0.29.1$' "$WORK_DIR/constraints-cpu.txt" || die "constraints 副本未替换 torchvision 版本"
run install-torch uv pip install --python "$RUN_VENV_DIR/bin/python" \
    --index-url https://download.pytorch.org/whl/cpu "torch==2.14.0" "torchvision==0.29.1"
run install-wheel uv pip install --python "$RUN_VENV_DIR/bin/python" \
    -c "$WORK_DIR/constraints-cpu.txt" "${WHEEL}[test]"
run pip-check uv pip check --python "$RUN_VENV_DIR/bin/python"
run freeze bash -c 'uv pip freeze --python "$1" > "$2"' _ "$RUN_VENV_DIR/bin/python" "$LOG_DIR/installed-packages.txt"

echo "==== 5. 冒烟验证 ===="
cat > "$WORK_DIR/smoke.py" <<'PY'
import importlib.metadata as md
import json
import sys
from importlib.resources import files

import torch
import torchvision
import transformers
import skycua
from skycua import native_protocol, unified_actions
from skycua.serving import (
    ActionPlan,
    ActRequest,
    AtomicAction,
    HttpPolicy,
    LocalPolicy,
    RoutingState,
)
from skycua.serving import launch as serving_launch
from skycua.serving import server as serving_server

expected = sys.argv[1]
print("torch", torch.__version__, "torchvision", torchvision.__version__, "transformers", transformers.__version__)
print("skycua", md.version("skycua"), skycua.__file__)
path = str(skycua.__file__).replace("\\", "/")
assert "site-packages" in path, f"not installed from wheel: {path}"
assert md.version("skycua") == expected
assert transformers.__version__ == "5.27.1"
assert not torch.cuda.is_available(), "expected CPU-only torch"
asset_root = files("skycua").joinpath("agent_venus_assets")
for name in ("settings.json", "tools.json", "system.txt"):
    resource = asset_root.joinpath(name)
    assert resource.is_file(), f"missing package data: {name}"
    assert resource.read_text(encoding="utf-8").strip(), f"empty package data: {name}"
tools = json.loads(asset_root.joinpath("tools.json").read_text(encoding="utf-8"))
print("agent_venus_assets tools", len(tools))
assert len(tools) > 0
assert callable(serving_launch.main)
assert callable(serving_server.serve)
action = unified_actions.from_platform("webarena", "click(1, 2)")
assert unified_actions.to_platform("webarena", action) == "click(1, 2)"
print("PASS: SkyCUA import, package assets, serving/action modules and versions verified")
PY
run import-check bash -c 'cd /tmp && "$1" "$2" "$3"' _ \
    "$RUN_VENV_DIR/bin/python" "$WORK_DIR/smoke.py" "$VERSION"
grep -q 'PASS: SkyCUA import' "$LOG_DIR/import-check.log" || { cat "$LOG_DIR/import-check.log" >&2; die "SkyCUA 导入冒烟未通过"; }

run cli-help bash -c 'cd /tmp && "$1" --help' _ "$RUN_VENV_DIR/bin/skycua-serve"
grep -q -- '--model' "$LOG_DIR/cli-help.log" || die "skycua-serve --help 缺少 --model"
grep -q -- '--backend' "$LOG_DIR/cli-help.log" || die "skycua-serve --help 缺少 --backend"
grep -q -- '--host' "$LOG_DIR/cli-help.log" || die "skycua-serve --help 缺少 --host"
grep -q -- '--port' "$LOG_DIR/cli-help.log" || die "skycua-serve --help 缺少 --port"

run pytest bash -c 'cd "$1" && HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 "$2" -m pytest -q -o pythonpath=.' _ \
    "$SRC_DIR" "$RUN_VENV_DIR/bin/python"
grep -q 'passed' "$LOG_DIR/pytest.log" || { tail -n 120 "$LOG_DIR/pytest.log" >&2; die "SkyCUA pytest 未运行或未通过"; }

echo "==== 6. 打包产物 ===="
cp "$WHEEL" "$SDIST" "$ART_DIR/"
cp "$LOG_DIR/installed-packages.txt" "$ART_DIR/"
cp "$SRC_DIR/LICENSE" "$ART_DIR/LICENSE" 2>/dev/null || true
cp "$SRC_DIR/README.md" "$ART_DIR/README.md" 2>/dev/null || true

{
    echo "==== build (tail) ===="
    tail -n 80 "$LOG_DIR/build.log"
    echo "==== twine check ===="
    cat "$LOG_DIR/twine-check.log"
    echo "==== pip check ===="
    cat "$LOG_DIR/pip-check.log"
    echo "==== import check ===="
    cat "$LOG_DIR/import-check.log"
    echo "==== cli --help (head) ===="
    sed -n '1,80p' "$LOG_DIR/cli-help.log"
    echo "==== pytest (tail) ===="
    tail -n 120 "$LOG_DIR/pytest.log"
    echo "PASS: SkyCUA wheel/sdist + twine + install + assets + CLI + pytest verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=Accio-org/SkyCUA
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python=$(python3 --version)
uv=$(uv --version)
wheel=$(basename "$WHEEL")
sdist=$(basename "$SDIST")
runtime=torch-2.14.0-cpu + torchvision-0.29.1-cpu + transformers-5.27.1
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 7. 归档校验 ===="
[ -s "$ART_DIR/$(basename "$WHEEL")" ] || die "artifact 缺少 wheel"
[ -s "$ART_DIR/$(basename "$SDIST")" ] || die "artifact 缺少 sdist"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: SkyCUA 源码构建完成（version=${VERSION} commit=${SHORT_COMMIT}）"
