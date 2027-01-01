#!/usr/bin/env bash
# Agent Sprite Forge（0x0funky/agent-sprite-forge）Linux x86_64 源码与技能插件构建。
# 上游没有 setup.py/pyproject，是 Python 技能插件仓库：确定性处理器位于
# skills/*/scripts 与 shared，根 plugin.json 记录版本。构建流程：
#   1. 克隆 main，在 venv 中安装 requirements-dev.txt
#   2. compileall 校验 src/shared/skills/tools 全部 Python 源码
#   3. 运行 tools/install_skills.py --apply 生成可分发技能包与安装清单
#   4. 运行上游契约测试 tests/test_contracts.py 与 CLI --help 编码测试
#   5. 产出完整源码包 tar.gz、技能包 tar.gz、版本/提交/校验和与冒烟日志
set -euo pipefail

NAME='agent_sprite_forge'
REPO_URL='https://github.com/0x0funky/agent-sprite-forge.git'
BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/agent-sprite-forge"
VENV_DIR="$WORK_DIR/venv"
SKILLS_DEST="$WORK_DIR/skills-installed"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run() {
    local name="$1"; shift
    local logf="$LOG_DIR/${name}.log"
    local start end rc
    start="$(date -u +%s)"
    log "开始 ${name}: $*"
    set +e
    "$@" >"$logf" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "---- ${name} 失败（exit=${rc}），日志末尾 ----" >&2
        tail -n 220 "$logf" >&2 || true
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
git --version
for p in git python3 tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 取源码与版本 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(python3 -c "import json; print(json.load(open('plugin.json'))['version'])")"
[ -n "$VERSION" ] || die "无法从 plugin.json 解析版本"
log "version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 2. 安装依赖 ===="
run venv python3 -m venv "$VENV_DIR"
run pip-upgrade "$VENV_DIR/bin/python" -m pip install --quiet --upgrade pip
run pip-install "$VENV_DIR/bin/python" -m pip install --quiet -r requirements-dev.txt
"$VENV_DIR/bin/python" -m pip freeze > "$LOG_DIR/pip_freeze.txt" 2>&1 || true

echo "==== 3. 编译检查与技能安装 ===="
run compileall "$VENV_DIR/bin/python" -m compileall -q src shared skills tools
run skills-install "$VENV_DIR/bin/python" tools/install_skills.py --apply --dest "$SKILLS_DEST"
[ -f "$SKILLS_DEST/.agent-sprite-forge.install.json" ] || die "缺少技能安装清单"
SKILL_COUNT="$(find "$SKILLS_DEST" -name SKILL.md -type f | wc -l)"
[ "$SKILL_COUNT" -gt 0 ] || die "未安装任何技能"
log "installed_skills=${SKILL_COUNT}"

echo "==== 4. 上游测试冒烟 ===="
run pytest-contracts "$VENV_DIR/bin/python" -m pytest -q tests/test_contracts.py
run pytest-cli-encoding "$VENV_DIR/bin/python" -m pytest -q tests/test_cli_encoding.py

echo "==== 5. 打包产物 ===="
run source-tar tar --exclude=.git --exclude='__pycache__' --exclude='*.pyc' --exclude='.pytest_cache' \
    -czf "$ART_DIR/agent-sprite-forge-${VERSION}-source.tar.gz" -C "$WORK_DIR" "agent-sprite-forge"
STAGE_SKILLS="$WORK_DIR/skill-stage/agent-sprite-forge-${VERSION}-skills"
mkdir -p "$STAGE_SKILLS"
cp -a "$SKILLS_DEST/." "$STAGE_SKILLS/"
run skills-tar tar -czf "$ART_DIR/agent-sprite-forge-${VERSION}-skills.tar.gz" \
    -C "$WORK_DIR/skill-stage" "agent-sprite-forge-${VERSION}-skills"

{
    echo "==== compileall ===="
    cat "$LOG_DIR/compileall.log"
    echo "==== skills install (tail) ===="
    tail -n 40 "$LOG_DIR/skills-install.log"
    echo "==== test_contracts ===="
    cat "$LOG_DIR/pytest-contracts.log"
    echo "==== test_cli_encoding ===="
    cat "$LOG_DIR/pytest-cli-encoding.log"
    echo "PASS: agent-sprite-forge compileall + skills install (${SKILL_COUNT}) + pytest smoke verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=0x0funky/agent-sprite-forge
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python=$(python3 --version 2>&1)
skills_installed=${SKILL_COUNT}
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"
cp "$LOG_DIR/pip_freeze.txt" "$ART_DIR/pip_freeze.txt" 2>/dev/null || true

echo "==== 6. 归档校验 ===="
[ -s "$ART_DIR/agent-sprite-forge-${VERSION}-source.tar.gz" ] || die "源码包为空"
[ -s "$ART_DIR/agent-sprite-forge-${VERSION}-skills.tar.gz" ] || die "技能包为空"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: Agent Sprite Forge 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
