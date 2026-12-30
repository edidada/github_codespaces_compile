#!/usr/bin/env bash
# Ponytail（DietrichGebert/ponytail）Linux x86_64 构建/打包校验。
# 上游是面向 20+ AI agent 的 skill/plugin 集合（无编译期），发布产物是 npm 包
# @dietrichgebert/ponytail。本脚本执行上游 CI 全部校验 + 打包 + 安装冒烟：
#   1. check-rule-copies / check-versions
#   2. npm test（含 pi-extension 子项目测试）
#   3. benchmarks/agentic/run.py --selftest（Python，pandas）
#   4. Hermes Python 插件语法与 register 冒烟
#   5. npm pack 生成官方 tarball 并解包安装，验证 OpenCode/Pi 插件 API 与指令生成
#   6. 生成完整源码快照 tar.gz（含所有宿主适配文件，供离线安装）
set -euo pipefail

NAME='ponytail'
REPO_URL='https://github.com/DietrichGebert/ponytail.git'
BRANCH='main'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/ponytail"
VENV_DIR="$WORK_DIR/venv"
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
    echo "---- ${name} 失败用例（exit=${rc}）----" >&2
    grep -n -A 25 -E '^not ok ' "$logf" | head -n 120 >&2 || true
    echo "---- ${name} 输出末尾（exit=${rc}）----" >&2
    tail -n 120 "$logf" >&2 || true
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
echo "node=$(node --version 2>&1 || true)  npm=$(npm --version 2>&1 || true)  python3=$(python3 --version 2>&1 || true)"

echo "==== 1. 系统依赖（python venv） ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends python3-venv

echo "==== 2. 取源码 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=50 --branch "$BRANCH" --tags "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(node -p "require('./package.json').version")"
TAG="$(git describe --tags --always --match 'v*' 2>/dev/null || true)"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT} describe=${TAG}"

echo "==== 3. 上游一致性检查与测试 ===="
run check-rule-copies node scripts/check-rule-copies.js
run check-versions node scripts/check-versions.js
run npm-test npm test

echo "==== 4. Python 侧校验（benchmark selftest + Hermes 插件） ===="
run py-venv python3 -m venv "$VENV_DIR"
run py-pandas bash -c '"$1" -m pip install --disable-pip-version-check --quiet pandas' _ "$VENV_DIR/bin/python"
run benchmark-selftest "$VENV_DIR/bin/python" benchmarks/agentic/run.py --selftest

cat > "$WORK_DIR/smoke_hermes.py" <<'PY'
import importlib.util
import pathlib
import sys


def load(path):
    spec = importlib.util.spec_from_file_location("ponytail_hermes", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


root = pathlib.Path(sys.argv[1]).resolve()
mod = load(root / "__init__.py")
assert callable(mod.register)
ctx_text = mod.build_injected_context("full")
assert "PONYTAIL MODE ACTIVE" in ctx_text, ctx_text[:100]


class Ctx:
    def __init__(self):
        self.skills = []
        self.hooks = []
        self.commands = []

    def register_skill(self, name, path):
        self.skills.append(name)

    def register_hook(self, name, fn):
        self.hooks.append(name)

    def register_command(self, name, fn, **kwargs):
        self.commands.append(name)


ctx = Ctx()
mod.register(ctx)
assert "ponytail" in ctx.skills, ctx.skills
assert "pre_llm_call" in ctx.hooks, ctx.hooks
assert "ponytail-review" in ctx.commands and "ponytail-task-to-pr" in ctx.commands, ctx.commands
print("PASS: Hermes plugin register + context; skills=%d hooks=%d commands=%d" % (
    len(ctx.skills), len(ctx.hooks), len(ctx.commands)))
PY
run py-compile python3 -m py_compile __init__.py
run hermes-smoke python3 "$WORK_DIR/smoke_hermes.py" "$SRC_DIR"

echo "==== 5. npm pack 打包 ===="
run npm-pack npm pack --pack-destination "$ART_DIR"
TARBALL="$(find "$ART_DIR" -maxdepth 1 -type f -name '*.tgz' | head -n 1)"
[ -n "$TARBALL" ] || die "npm pack 未生成 tgz"
TARBALL_NAME="$(basename "$TARBALL")"
tar -tzf "$TARBALL" | sort > "$LOG_DIR/tarball-contents.txt"
log "tarball=${TARBALL_NAME} files=$(wc -l < "$LOG_DIR/tarball-contents.txt")"
for required in \
  package/package.json \
  package/.opencode/plugins/ponytail.mjs \
  package/hooks/ponytail-instructions.js \
  package/skills/ponytail/SKILL.md \
  package/scripts/uninstall.js \
  package/scripts/cursor-hooks.js \
  package/pi-extension/index.js \
  package/AGENTS.md \
  package/LICENSE; do
  grep -Fxq "$required" "$LOG_DIR/tarball-contents.txt" || die "npm tarball 缺少文件：${required}"
done

cat > "$WORK_DIR/smoke_npm.mjs" <<'JS'
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import plugin from '@dietrichgebert/ponytail';

const root = path.resolve('node_modules/@dietrichgebert/ponytail');
for (const rel of ['skills/ponytail/SKILL.md', 'hooks/ponytail-instructions.js', 'scripts/uninstall.js', 'pi-extension/index.js', 'LICENSE']) {
  if (!fs.existsSync(path.join(root, rel))) throw new Error('installed package missing ' + rel);
}
if (plugin.id !== 'ponytail') throw new Error('unexpected plugin id: ' + plugin.id);
if (typeof plugin.setup !== 'function' || typeof plugin.server !== 'function') throw new Error('plugin API missing');
const v1 = await plugin.server({});
if (!v1 || typeof v1.config !== 'function' || typeof v1['experimental.chat.system.transform'] !== 'function') {
  throw new Error('OpenCode v1 server API missing');
}
const require = createRequire(import.meta.url);
const { getPonytailInstructions } = require(path.join(root, 'hooks/ponytail-instructions.js'));
const instructions = getPonytailInstructions('full');
if (typeof instructions !== 'string' || !instructions.includes('PONYTAIL MODE ACTIVE')) {
  throw new Error('instructions builder failed');
}
const skill = fs.readFileSync(path.join(root, 'skills/ponytail/SKILL.md'), 'utf8');
if (skill.length < 1000) throw new Error('skill content too small');
console.log('PASS: npm install + OpenCode plugin API + instructions + skill files; instructions_len=' + instructions.length);
JS
run npm-smoke bash -c '
  set -euo pipefail
  tarball="$1"; smoke="$2"; smoke_js="$3"
  rm -rf "$smoke"
  mkdir -p "$smoke"
  cp "$smoke_js" "$smoke/smoke.mjs"
  cd "$smoke"
  npm init -y >/dev/null 2>&1
  npm install --ignore-scripts --no-audit --no-fund --no-package-lock "$tarball"
  node smoke.mjs
' _ "$TARBALL" "$WORK_DIR/npm-smoke" "$WORK_DIR/smoke_npm.mjs"

echo "==== 6. 源码快照与产物归档 ===="
STAGE_ROOT="$WORK_DIR/stage"
PKG_SRC="$STAGE_ROOT/ponytail-${VERSION}"
mkdir -p "$PKG_SRC"
git archive --format=tar HEAD | tar -x -C "$PKG_SRC"
[ -f "$PKG_SRC/package.json" ] && [ -f "$PKG_SRC/skills/ponytail/SKILL.md" ] || die "源码快照不完整"
run archive-src bash -c 'tar -C "$1" -czf "$2" "$3"' \
  _ "$STAGE_ROOT" "$ART_DIR/ponytail-${VERSION}-linux-x64.tar.gz" "ponytail-${VERSION}"

cp "$LOG_DIR/npm-smoke.log" "$ART_DIR/BUILD_SMOKE.log"
cp "$LOG_DIR/npm-test.log" "$ART_DIR/npm-test.log"
cp "$LOG_DIR/hermes-smoke.log" "$ART_DIR/hermes-smoke.log"
cat > "$ART_DIR/VERSION.txt" <<EOF
project=DietrichGebert/ponytail
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
git_describe=${TAG}
built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')
node=$(node --version)
npm=$(npm --version)
python3=$(python3 --version 2>&1)
npm_package=${TARBALL_NAME}
source_archive=ponytail-${VERSION}-linux-x64.tar.gz
checks=check-rule-copies,check-versions,npm-test,benchmark-selftest,hermes-smoke,npm-pack,npm-install-smoke
EOF

echo "==== 7. 归档校验 ===="
[ -n "$(ls -A "$ART_DIR" 2>/dev/null)" ] || die "产物目录为空"
tar -tzf "$ART_DIR/ponytail-${VERSION}-linux-x64.tar.gz" | sed -n '1,20p'
( cd "$ART_DIR" && find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
echo "---- 产物清单 ----"
ls -lh "$ART_DIR" | sed 's/^/  /'
echo "PASS: Ponytail 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT} tarball=${TARBALL_NAME}）"
