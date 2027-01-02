#!/usr/bin/env bash
# mattpocock/skills Linux 源码与技能包构建。
# 上游是 Agent Skills 仓库（Markdown 技能定义 + shell 维护脚本 + Node 校验脚本）。
# 构建流程：
#   1. 克隆 main，从 package.json 解析版本
#   2. npm ci 安装校验依赖（yaml / changesets）
#   3. 执行 SKILL.md frontmatter 与 plugin 版本校验、node --check、bash -n
#   4. 运行 scripts/list-skills.sh 冒烟并统计技能数
#   5. 产出源码包 tar.gz 与可分发的技能包 tar.gz、VERSION/校验和/冒烟日志
set -euo pipefail

NAME='skills'
REPO_URL='https://github.com/mattpocock/skills.git'
BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/skills"
BUNDLE_STAGE="$WORK_DIR/bundle-stage"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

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
node --version
npm --version
python3 --version
git --version
for p in git node npm python3 tar gzip sha256sum bash; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 取源码与版本 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(python3 -c "import json; print(json.load(open('package.json'))['version'])")"
[ -n "$VERSION" ] || die "无法从 package.json 解析版本"
log "version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 2. 安装 Node 校验依赖 ===="
run npm-ci npm ci --no-audit --no-fund

echo "==== 3. 校验技能 frontmatter 与脚本 ===="
run frontmatter npm run check-frontmatter
run plugin-version npm run check-plugin-version
run node-check bash -c 'set -e; for f in scripts/*.mjs scripts/*.js; do [ -e "$f" ] || continue; node --check "$f"; done'
run shell-check bash -c 'set -e; while IFS= read -r -d "" f; do bash -n "$f"; done < <(find . -path ./node_modules -prune -o -name "*.sh" -type f -print0)'
run list-skills bash scripts/list-skills.sh
grep -q 'SKILL.md' "$LOG_DIR/list-skills.log" || { cat "$LOG_DIR/list-skills.log" >&2; die "list-skills.sh 未输出任何 SKILL.md"; }
SKILL_COUNT="$(find skills -name SKILL.md -type f | wc -l | tr -d ' ')"
[ "$SKILL_COUNT" -gt 0 ] || die "未找到任何技能 SKILL.md"
log "skills=${SKILL_COUNT}"

echo "==== 4. 打包源码包与技能包 ===="
run source-tar git archive --format=tar.gz --prefix="mattpocock-skills-${VERSION}/" -o "$ART_DIR/mattpocock-skills-${VERSION}-source.tar.gz" HEAD
BUNDLE_DIR="$BUNDLE_STAGE/mattpocock-skills-${VERSION}"
mkdir -p "$BUNDLE_DIR"
cp -a skills "$BUNDLE_DIR/skills"
cp -a .claude-plugin "$BUNDLE_DIR/.claude-plugin" 2>/dev/null || true
cp -a docs "$BUNDLE_DIR/docs" 2>/dev/null || true
for f in README.md LICENSE GLOSSARY.md SCOPE.md AGENTS.md CHANGELOG.md; do
    [ -f "$f" ] && cp "$f" "$BUNDLE_DIR/$f" || true
done
cp "$LOG_DIR/list-skills.log" "$BUNDLE_DIR/skills-manifest.txt"
run bundle-tar tar -C "$BUNDLE_STAGE" -czf "$ART_DIR/mattpocock-skills-${VERSION}.tar.gz" "mattpocock-skills-${VERSION}"
run source-list tar -tzf "$ART_DIR/mattpocock-skills-${VERSION}-source.tar.gz"
run bundle-list tar -tzf "$ART_DIR/mattpocock-skills-${VERSION}.tar.gz"
grep -q 'skills/.*/SKILL.md' "$LOG_DIR/bundle-list.log" || die "技能包缺少 SKILL.md"
grep -q 'SKILL.md' "$LOG_DIR/source-list.log" || die "源码包缺少 SKILL.md"

cp "$LOG_DIR/list-skills.log" "$ART_DIR/skills-manifest.txt" 2>/dev/null || true
cp "$LOG_DIR/bundle-list.log" "$ART_DIR/bundle-files.txt" 2>/dev/null || true

{
    echo "==== check-frontmatter ===="
    cat "$LOG_DIR/frontmatter.log"
    echo "==== check-plugin-version ===="
    cat "$LOG_DIR/plugin-version.log"
    echo "==== node --check / bash -n ===="
    echo "PASS: all node/shell scripts syntax checked"
    echo "==== list-skills.sh (head) ===="
    sed -n '1,60p' "$LOG_DIR/list-skills.log"
    echo "==== skills count: ${SKILL_COUNT} ===="
    echo "PASS: skills frontmatter + plugin version + list-skills smoke verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=mattpocock/skills
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
node=$(node --version)
npm=$(npm --version)
skills=${SKILL_COUNT}
source_archive=mattpocock-skills-${VERSION}-source.tar.gz
bundle_archive=mattpocock-skills-${VERSION}.tar.gz
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 5. 归档校验 ===="
[ -s "$ART_DIR/mattpocock-skills-${VERSION}-source.tar.gz" ] || die "源码包为空"
[ -s "$ART_DIR/mattpocock-skills-${VERSION}.tar.gz" ] || die "技能包为空"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: mattpocock/skills 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
