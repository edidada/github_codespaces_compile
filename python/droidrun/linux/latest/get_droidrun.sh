#!/bin/bash
# Droidrun / Mobilerun（droidrun/droidrun -> droidrun/mobilerun）Linux latest 构建脚本。
#
# 上游：https://github.com/droidrun/droidrun（GitHub 重定向到 droidrun/mobilerun）
# 包名：mobilerun，构建后端 Hatchling；hatch_build.py 会把 skills 子模块中 pinned 的
# SKILL.md 等文件打进 wheel 的 mobilerun/assets/skills 与 sdist 的 skills/ + SKILLS-RECORD。
# 因此必须先递归初始化 skills 子模块，再执行 python -m build。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='droidrun'
REPO_URL="${DROIDRUN_REPO_URL:-https://github.com/droidrun/droidrun.git}"
REF="${DROIDRUN_REF:-main}"
WORK_DIR="${REPOSITORY_ROOT:-$TOP_DIR}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
DIST_DIR="$WORK_DIR/dist"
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
mkdir -p "$LOG_DIR" "$DIST_DIR" "$ART_DIR"

echo "==== 1. clone source with skills submodule ===="
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$REF" \
  --recurse-submodules --shallow-submodules "$REPO_URL" "$SRC_DIR" \
  || die "git clone failed: $REPO_URL @ $REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SUB_COMMIT="$(git -C skills rev-parse HEAD 2>/dev/null || true)"
[ -n "$SUB_COMMIT" ] || die "skills submodule not initialized"
VERSION="$(sed -n 's/^version[[:space:]]*=[[:space:]]*"\(.*\)"/\1/p' pyproject.toml | sed -n '1p')"
[ -n "$VERSION" ] || die "cannot parse version from pyproject.toml"
PY_REQ="$(sed -n 's/^requires-python[[:space:]]*=[[:space:]]*"\(.*\)"/\1/p' pyproject.toml | sed -n '1p')"
BACKEND="$(sed -n 's/^build-backend[[:space:]]*=[[:space:]]*"\(.*\)"/\1/p' pyproject.toml | sed -n '1p')"
log "ref=$REF commit=$COMMIT skills_commit=$SUB_COMMIT version=$VERSION requires-python=${PY_REQ:-?} backend=${BACKEND:-?}"
[ -f skills/mcp/shared/mobilerun/SKILL.md ] || die "skills submodule content missing"
SKILL_TRACKED="$(git -C skills ls-files '*/SKILL.md' 'SKILL.md' | wc -l | tr -d ' ')"
log "skills SKILL.md tracked files: $SKILL_TRACKED"
du -sh "$SRC_DIR" | sed 's/^/  src size: /'

echo "==== 2. build wheel + sdist ===="
python3 -m pip install --quiet --disable-pip-version-check --upgrade pip build \
  || die "pip install build failed"
set +e
python3 -m build --outdir "$DIST_DIR" >"$LOG_DIR/build.log" 2>&1
rc=$?
set -e
tail -n 60 "$LOG_DIR/build.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  echo "---- build.log tail ----"
  tail -n 120 "$LOG_DIR/build.log"
  die "python -m build failed (rc=$rc)"
fi

echo "==== 3. verify wheel / sdist ===="
shopt -s nullglob
whls=("$DIST_DIR"/mobilerun-*.whl)
sdists=("$DIST_DIR"/mobilerun-*.tar.gz)
shopt -u nullglob
[ "${#whls[@]}" -eq 1 ] || { ls -la "$DIST_DIR"; die "expected 1 wheel, got ${#whls[@]}"; }
[ "${#sdists[@]}" -eq 1 ] || { ls -la "$DIST_DIR"; die "expected 1 sdist, got ${#sdists[@]}"; }
WHL="${whls[0]}"
SDIST="${sdists[0]}"
EXPECT_WHL="mobilerun-${VERSION}-py3-none-any.whl"
[ "$(basename "$WHL")" = "$EXPECT_WHL" ] || die "wheel name $(basename "$WHL") != $EXPECT_WHL"
log "wheel=$(basename "$WHL") size=$(stat -c%s "$WHL")  sdist=$(basename "$SDIST") size=$(stat -c%s "$SDIST")"

unzip -tq "$WHL" >"$LOG_DIR/wheel_zip_test.log" 2>&1 || { tail -n 20 "$LOG_DIR/wheel_zip_test.log"; die "wheel zip integrity failed"; }
unzip -Z1 "$WHL" >"$LOG_DIR/wheel-filelist.txt"
tar -tzf "$SDIST" >"$LOG_DIR/sdist-filelist.txt"
for must in 'mobilerun/__init__.py' 'mobilerun/cli/app.py' 'mobilerun/assets/skills/mcp/shared/mobilerun/SKILL.md'; do
  grep -q "^${must}$" "$LOG_DIR/wheel-filelist.txt" || die "wheel missing $must"
done
for suffix in 'METADATA' 'WHEEL' 'RECORD' 'entry_points.txt'; do
  grep -q "\\.dist-info/${suffix}$" "$LOG_DIR/wheel-filelist.txt" || die "wheel missing dist-info/${suffix}"
done
SKILL_COUNT="$(grep -c '^mobilerun/assets/skills/.*/SKILL.md$' "$LOG_DIR/wheel-filelist.txt" || true)"
[ "$SKILL_COUNT" -ge 14 ] || die "wheel has only $SKILL_COUNT packaged SKILL.md files (expected >=14)"
log "PASS: wheel contains mobilerun package + $SKILL_COUNT bundled SKILL.md files"
for must in 'SKILLS-RECORD' 'skills/mcp/shared/mobilerun/SKILL.md' 'hatch_build.py' 'pyproject.toml'; do
  grep -q "/${must}$" "$LOG_DIR/sdist-filelist.txt" || die "sdist missing $must"
done
log "PASS: sdist contains SKILLS-RECORD + skills payload (python -m build also rebuilt wheel from sdist)"

unzip -p "$WHL" '*.dist-info/METADATA' >"$LOG_DIR/METADATA.txt"
unzip -p "$WHL" '*.dist-info/WHEEL' >"$LOG_DIR/WHEEL.txt"
unzip -p "$WHL" '*.dist-info/entry_points.txt' >"$LOG_DIR/entry_points.txt"
grep -E '^(Name|Version|Requires-Python): ' "$LOG_DIR/METADATA.txt" | sed 's/^/  /'
grep -E '^(Wheel-Version|Generator|Root-Is-Purelib|Tag): ' "$LOG_DIR/WHEEL.txt" | sed 's/^/  /'
grep -E '^mobilerun[[:space:]]*=' "$LOG_DIR/entry_points.txt" | sed 's/^/  /'
grep -q '^Name: mobilerun$' "$LOG_DIR/METADATA.txt" || die "wheel Name is not mobilerun"
grep -q "^Version: ${VERSION}$" "$LOG_DIR/METADATA.txt" || die "wheel Version mismatch"
grep -q '^Tag: py3-none-any$' "$LOG_DIR/WHEEL.txt" || die "wheel is not py3-none-any"
grep -Eq '^mobilerun[[:space:]]*=[[:space:]]*mobilerun\.cli\.app:cli$' "$LOG_DIR/entry_points.txt" || die "missing mobilerun console_script"
log "PASS: wheel metadata and entry points verified"

echo "==== 4. isolated venv smoke ===="
python3 -m venv "$VENV_DIR" || die "venv creation failed"
VENV_PY="$VENV_DIR/bin/python"
"$VENV_PY" -m pip install --quiet --disable-pip-version-check --upgrade pip \
  || die "venv pip upgrade failed"
set +e
"$VENV_PY" -m pip install --quiet --disable-pip-version-check "$WHL" >"$LOG_DIR/smoke_install.log" 2>&1
rc=$?
set -e
tail -n 40 "$LOG_DIR/smoke_install.log" | sed 's/^/  /'
[ "$rc" -eq 0 ] || die "pip install wheel failed (rc=$rc)"
"$VENV_PY" -m pip freeze >"$LOG_DIR/pip_freeze.txt"

mkdir -p "$WORK_DIR/mobilerun_config"
set +e
env DO_NOT_TRACK=1 MOBILERUN_USER_CONFIG_DIR="$WORK_DIR/mobilerun_config" \
  "$VENV_DIR/bin/mobilerun" --version >"$LOG_DIR/smoke_version.log" 2>&1
rc1=$?
env DO_NOT_TRACK=1 MOBILERUN_USER_CONFIG_DIR="$WORK_DIR/mobilerun_config" \
  "$VENV_DIR/bin/mobilerun" skills list --json >"$LOG_DIR/smoke_skills.json" 2>"$LOG_DIR/smoke_skills.err"
rc2=$?
set -e
cat "$LOG_DIR/smoke_version.log" | sed 's/^/  version: /'
[ "$rc1" -eq 0 ] || { cat "$LOG_DIR/smoke_version.log"; die "mobilerun --version failed"; }
grep -q "$VERSION" "$LOG_DIR/smoke_version.log" || die "mobilerun --version missing $VERSION"
[ "$rc2" -eq 0 ] || { cat "$LOG_DIR/smoke_skills.err"; die "mobilerun skills list failed"; }
python3 - "$LOG_DIR/smoke_skills.json" >"$LOG_DIR/smoke_parse.log" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as stream:
    entries = json.load(stream)

if not isinstance(entries, list) or len(entries) < 14:
    count = len(entries) if isinstance(entries, list) else type(entries).__name__
    raise SystemExit(f"expected >=14 bundled skills, got {count}")
paths = {entry.get("path") for entry in entries}
if "mcp/shared/mobilerun" not in paths:
    raise SystemExit(f"missing bundled mcp/shared/mobilerun skill; sample={sorted(str(p) for p in paths)[:5]}")
print(f"PASS: CLI listed {len(entries)} bundled skills (including mcp/shared/mobilerun)")
PY
cat "$LOG_DIR/smoke_parse.log" | sed 's/^/  /'

echo "==== 5. archive artifacts ===="
cp "$WHL" "$SDIST" "$ART_DIR/"
cp "$LOG_DIR/wheel-filelist.txt" "$LOG_DIR/sdist-filelist.txt" "$LOG_DIR/METADATA.txt" "$LOG_DIR/WHEEL.txt" "$LOG_DIR/entry_points.txt" "$ART_DIR/"
cp "$LOG_DIR/build.log" "$LOG_DIR/smoke_install.log" "$LOG_DIR/smoke_version.log" "$LOG_DIR/smoke_skills.json" "$LOG_DIR/smoke_parse.log" "$LOG_DIR/pip_freeze.txt" "$ART_DIR/"
cat >"$ART_DIR/build-info.txt" <<EOF
project=droidrun/droidrun (Droidrun -> Mobilerun Python package)
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
skills_submodule_commit=${SUB_COMMIT}
version=${VERSION}
requires_python=${PY_REQ}
build_backend=${BACKEND}
build_command=python -m build --outdir dist
artifact_wheel=$(basename "$WHL")
artifact_sdist=$(basename "$SDIST")
bundled_skills=${SKILL_COUNT}
python=$(python3 --version 2>&1)
os=$(uname -s) arch=$(uname -m)
smoke=mobilerun --version + mobilerun skills list --json in isolated venv with full runtime dependencies; skills payload present in wheel and sdist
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
echo "PASS: Droidrun/Mobilerun ${VERSION} build and smoke passed (commit=${COMMIT})"
