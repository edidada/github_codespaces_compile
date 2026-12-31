#!/usr/bin/env bash
# Decepticon（BitterSecurity/Decepticon）Linux x86_64 Python 源码构建。
# 上游是 Python 3.13 monorepo，packages/ 下提供三个 Hatchling 包：
#   decepticon-core（契约层，无框架运行时依赖）
#   decepticon-sdk（插件作者 SDK 与 decepticon-sdk CLI）
#   decepticon（框架主包）
# 脚本构建三个 wheel，并在独立 venv 验证元数据、core/sdk 导入、CLI --help
# 与插件脚手架生成；不安装重型 LLM 运行时依赖、不启动容器。
set -euo pipefail

NAME='decepticon'
REPO_URL='https://github.com/BitterSecurity/Decepticon.git'
BRANCH='main'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/Decepticon"
DIST_DIR="$WORK_DIR/dist"
UNIT_VENV_DIR="$WORK_DIR/unit-venv"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$DIST_DIR"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run() {
    local step="$1"; shift
    local logf="$LOG_DIR/${step}.log"
    local start end rc
    start="$(date -u +%s)"
    log "开始 ${step} ..."
    set +e
    "$@" >"$logf" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "---- ${step} 失败（exit=${rc}），日志末尾 ----" >&2
        tail -n 220 "$logf" >&2 || true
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
python3 -c 'import sys; assert sys.version_info[:2] == (3, 13), sys.version' || die "Decepticon 需要 Python 3.13"

echo "==== 1. 取源码 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
UPSTREAM_VERSION="$(tr -d '\r\n' < VERSION)"
[ -n "$UPSTREAM_VERSION" ] || die "无法读取 VERSION"
WHEEL_VERSION="${UPSTREAM_VERSION}.dev0"
log "PASS: source ready version=${UPSTREAM_VERSION} wheel_version=${WHEEL_VERSION} commit=${SHORT_COMMIT}"

echo "==== 2. 构建三个 wheel ===="
run build-tools python3 -m pip install --quiet --upgrade pip build hatchling
for pkg in decepticon-core decepticon-sdk decepticon; do
    [ -f "$SRC_DIR/packages/$pkg/pyproject.toml" ] || die "缺少 packages/$pkg/pyproject.toml"
    run "build-${pkg}" python3 -m build --wheel --no-isolation --outdir "$DIST_DIR" "$SRC_DIR/packages/$pkg"
done
WHEELS=( "$DIST_DIR"/decepticon_core-*.whl "$DIST_DIR"/decepticon_sdk-*.whl "$DIST_DIR"/decepticon-*.whl )
for w in "${WHEELS[@]}"; do
    [ -s "$w" ] || die "未生成预期 wheel: $w"
    log "wheel=$(basename "$w")"
done

echo "==== 3. 冒烟测试 ===="
run run-venv python3 -m venv "$UNIT_VENV_DIR"
run pip-wheels "$UNIT_VENV_DIR/bin/python" -m pip install --quiet --no-deps "${WHEELS[@]}"
run pip-deps "$UNIT_VENV_DIR/bin/python" -m pip install --quiet "pydantic>=2" "pydantic-settings>=2" "typing-extensions>=4" "typer>=0.9"
"$UNIT_VENV_DIR/bin/python" -m pip freeze > "$LOG_DIR/pip_freeze.txt" 2>&1 || true

cat > "$WORK_DIR/smoke.py" <<'PY'
import sys
from importlib.metadata import version

import decepticon_core
import decepticon_sdk
from decepticon_core.registry import PluginRegistry, RoleRegistry
from decepticon_sdk import MiddlewareSlot, PluginBundle, PluginRegistry as SDKPluginRegistry

upstream, expected_dist = sys.argv[1], sys.argv[2]
for dist in ("decepticon-core", "decepticon-sdk", "decepticon"):
    got = version(dist)
    print(dist, got)
    assert got == expected_dist, (dist, got, expected_dist)
assert decepticon_core.__version__ == f"{upstream}-dev", decepticon_core.__version__
assert decepticon_sdk.__version__ == f"{upstream}-dev", decepticon_sdk.__version__
assert PluginRegistry is SDKPluginRegistry and RoleRegistry is not None
assert MiddlewareSlot is not None and PluginBundle is not None
print("PASS: decepticon wheels import + metadata + contracts")
PY
run smoke "$UNIT_VENV_DIR/bin/python" "$WORK_DIR/smoke.py" "$UPSTREAM_VERSION" "$WHEEL_VERSION"
run smoke-framework env DECEPTICON_SKIP_BOOT=1 "$UNIT_VENV_DIR/bin/python" -c "import decepticon; assert decepticon.__version__ == '${UPSTREAM_VERSION}-dev', decepticon.__version__; print('decepticon', decepticon.__version__)"
run sdk-cli-help "$UNIT_VENV_DIR/bin/decepticon-sdk" --help
grep -qi 'Usage' "$LOG_DIR/sdk-cli-help.log" || die "decepticon-sdk --help 缺少 Usage"
run sdk-cli-scaffold "$UNIT_VENV_DIR/bin/decepticon-sdk" plugin new --kind=tool --name=smoke-plugin --path "$WORK_DIR/smoke-plugin"
[ -f "$WORK_DIR/smoke-plugin/pyproject.toml" ] || die "decepticon-sdk 未生成 scaffold pyproject.toml"
[ -f "$WORK_DIR/smoke-plugin/src/smoke_plugin/__init__.py" ] || die "decepticon-sdk 未生成 scaffold 模块"

echo "==== 4. 收集产物 ===="
cp "${WHEELS[@]}" "$ART_DIR/"
install -m 0644 LICENSE "$ART_DIR/LICENSE"
cp "$LOG_DIR/pip_freeze.txt" "$ART_DIR/pip_freeze.txt"
cat > "$ART_DIR/VERSION.txt" <<EOF
project=BitterSecurity/Decepticon
repo=${REPO_URL}
ref=${BRANCH}
version=${UPSTREAM_VERSION}
wheel_version=${WHEEL_VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python=$(python3 --version 2>&1)
wheels=$(for w in "${WHEELS[@]}"; do basename "$w"; done | paste -sd, -)
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

{
    echo "==== python smoke ===="
    cat "$LOG_DIR/smoke.log"
    echo "==== framework import ===="
    cat "$LOG_DIR/smoke-framework.log"
    echo "==== decepticon-sdk --help (head) ===="
    sed -n '1,40p' "$LOG_DIR/sdk-cli-help.log"
    echo "==== decepticon-sdk plugin new ===="
    cat "$LOG_DIR/sdk-cli-scaffold.log"
    echo "PASS: decepticon wheels + CLI + scaffold smoke verified"
} > "$ART_DIR/${NAME}-smoke.log"
cp "$LOG_DIR"/build-*.log "$ART_DIR/" 2>/dev/null || true

echo "==== 5. 归档校验 ===="
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: Decepticon 源码编译完成（version=${UPSTREAM_VERSION} commit=${SHORT_COMMIT}）"
