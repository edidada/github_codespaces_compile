#!/bin/bash
# MobiAgent（IPADS-SAI/MobiAgent）Linux latest 构建脚本。
#
# 同时构建该仓库的两类可交付产物：
#   1. Android 客户端 app/（AGP 8.3.0 / compileSdk 34 / JDK 17 / Gradle 8.14 wrapper）：
#      使用仓库内 gradle-wrapper.jar 执行 assembleDebug，并用 aapt2/apksigner/zipalign 校验 APK；
#   2. MobiFlow/avdag（Python 0.0.1，setuptools）：构建 wheel + sdist，在隔离 venv 中
#      smoke 安装并运行 load_task / DAG / verify_task 闭环；同时用 compileall 校验
#      runner / agent_rr / phone_runner / utils Python 源码，并打包 runner 源码归档。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='mobiagent'
REPO_URL="${MOBIAGENT_REPO_URL:-https://github.com/IPADS-SAI/MobiAgent.git}"
REF="${MOBIAGENT_REF:-main}"
WORK_DIR="${REPOSITORY_ROOT:-$TOP_DIR}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
DIST_DIR="$WORK_DIR/dist"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"
VENV_DIR="$WORK_DIR/venv_avdag"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. host ===="
uname -a || true
python3 --version
java -version 2>&1 || true
git --version
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
df -h / | sed -n '1,2p' || true
ANDROID_HOME="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
export ANDROID_HOME
export ANDROID_SDK_ROOT="$ANDROID_HOME"
[ -n "$ANDROID_HOME" ] && [ -d "$ANDROID_HOME" ] || die "ANDROID_HOME is not set or missing: '$ANDROID_HOME'"
log "ANDROID_HOME=$ANDROID_HOME"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$DIST_DIR" "$ART_DIR"
mkdir -p "$DIST_DIR/python"

echo "==== 1. clone source ===="
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$REF" "$REPO_URL" "$SRC_DIR" \
  || die "git clone failed: $REPO_URL @ $REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT="${COMMIT:0:12}"
log "ref=$REF commit=$COMMIT"

[ -f app/settings.gradle ] || die "missing app/settings.gradle"
[ -f app/gradle/wrapper/gradle-wrapper.jar ] || die "missing app/gradle/wrapper/gradle-wrapper.jar"
[ -f app/gradle/wrapper/gradle-wrapper.properties ] || die "missing gradle-wrapper.properties"
[ -f app/app/build.gradle ] || die "missing app/app/build.gradle"
[ -f MobiFlow/pyproject.toml ] || die "missing MobiFlow/pyproject.toml"
APP_VERSION="$(sed -n "s/^[[:space:]]*versionName[[:space:]]*[\"']\\([^\"']*\\)[\"'].*/\\1/p" app/app/build.gradle | sed -n '1p')"
[ -n "$APP_VERSION" ] || die "cannot parse Android versionName from app/app/build.gradle"
AVDAG_VERSION="$(sed -n 's/^version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' MobiFlow/pyproject.toml | sed -n '1p')"
[ -n "$AVDAG_VERSION" ] || die "cannot parse avdag version from MobiFlow/pyproject.toml"
log "android versionName=$APP_VERSION  avdag version=$AVDAG_VERSION"

echo "==== 2. build Android APK (gradle wrapper assembleDebug) ===="
cd "$SRC_DIR/app"
printf 'sdk.dir=%s\n' "$ANDROID_HOME" >local.properties
export GRADLE_USER_HOME="$WORK_DIR/gradle_home"
set +e
java -cp gradle/wrapper/gradle-wrapper.jar org.gradle.wrapper.GradleWrapperMain \
  --no-daemon --console=plain --stacktrace assembleDebug >"$LOG_DIR/android_gradle.log" 2>&1
rc=$?
set -e
tail -n 80 "$LOG_DIR/android_gradle.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  echo "---- android_gradle.log tail ----"
  tail -n 180 "$LOG_DIR/android_gradle.log"
  die "gradle assembleDebug failed (rc=$rc)"
fi
APK_SRC="$SRC_DIR/app/app/build/outputs/apk/debug/app-debug.apk"
[ -f "$APK_SRC" ] || { find "$SRC_DIR/app" -name '*.apk' -print; die "app-debug.apk not found"; }
APK_ART="$ART_DIR/MobiAgent-${APP_VERSION}-${SHORT}-debug.apk"
cp "$APK_SRC" "$APK_ART"
APK_SIZE="$(stat -c%s "$APK_ART")"
[ "$APK_SIZE" -gt 100000 ] || die "APK suspiciously small: $APK_SIZE bytes"
log "APK=$(basename "$APK_ART") size=$APK_SIZE"

BT_DIR="$ANDROID_HOME/build-tools/34.0.0"
[ -x "$BT_DIR/aapt2" ] || { find "$ANDROID_HOME/build-tools" -maxdepth 1 -mindepth 1 -type d -print; die "build-tools 34.0.0 not found"; }
[ -x "$BT_DIR/apksigner" ] || die "apksigner missing in $BT_DIR"
[ -x "$BT_DIR/zipalign" ] || die "zipalign missing in $BT_DIR"

unzip -tq "$APK_ART" >"$LOG_DIR/apk_zip_test.log" 2>&1 || { cat "$LOG_DIR/apk_zip_test.log"; die "APK zip integrity failed"; }
unzip -l "$APK_ART" >"$LOG_DIR/apk_contents.txt"
for entry in classes.dex AndroidManifest.xml resources.arsc; do
  grep -q " ${entry}$" "$LOG_DIR/apk_contents.txt" || die "APK missing $entry"
done
"$BT_DIR/aapt2" dump badging "$APK_ART" >"$LOG_DIR/apk_badging.txt" 2>&1 \
  || { cat "$LOG_DIR/apk_badging.txt"; die "aapt2 dump badging failed"; }
grep -q "^package: name='com.mobi.agent'" "$LOG_DIR/apk_badging.txt" || die "APK package name mismatch"
grep -q "versionName='${APP_VERSION}'" "$LOG_DIR/apk_badging.txt" || die "APK versionName mismatch"
grep -q "sdkVersion:'26'" "$LOG_DIR/apk_badging.txt" || die "APK minSdk mismatch"
grep -q "targetSdkVersion:'34'" "$LOG_DIR/apk_badging.txt" || die "APK targetSdk mismatch"
grep -E "^(package:|sdkVersion:|targetSdkVersion:|application-label:)" "$LOG_DIR/apk_badging.txt" | sed 's/^/  /'
set +e
"$BT_DIR/apksigner" verify --verbose --print-certs "$APK_ART" >"$LOG_DIR/apk_signer.log" 2>&1
rc=$?
set -e
tail -n 25 "$LOG_DIR/apk_signer.log" | sed 's/^/  /'
[ "$rc" -eq 0 ] || { cat "$LOG_DIR/apk_signer.log"; die "apksigner verify failed (rc=$rc)"; }
grep -q '^Verifies$' "$LOG_DIR/apk_signer.log" || die "apksigner output missing Verifies"
set +e
"$BT_DIR/zipalign" -c -v 4 "$APK_ART" >"$LOG_DIR/apk_zipalign.log" 2>&1
rc=$?
set -e
[ "$rc" -eq 0 ] || { cat "$LOG_DIR/apk_zipalign.log"; die "zipalign check failed (rc=$rc)"; }
grep -qi 'Verification successful' "$LOG_DIR/apk_zipalign.log" || die "zipalign verification marker missing"
log "PASS: APK zip/aapt2 badging/apksigner/zipalign all verified"

echo "==== 3. build MobiFlow avdag wheel + sdist ===="
cd "$SRC_DIR/MobiFlow"
python3 -m pip install --quiet --disable-pip-version-check --upgrade pip \
  || die "system pip upgrade failed"
python3 -m pip install --quiet --disable-pip-version-check --upgrade build \
  || die "install build failed"
set +e
python3 -m build --outdir "$DIST_DIR/python" >"$LOG_DIR/avdag_build.log" 2>&1
rc=$?
set -e
tail -n 70 "$LOG_DIR/avdag_build.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  echo "---- avdag_build.log tail ----"
  tail -n 160 "$LOG_DIR/avdag_build.log"
  die "avdag python -m build failed (rc=$rc)"
fi
shopt -s nullglob
avdag_whls=("$DIST_DIR/python"/avdag-*.whl)
avdag_sdists=("$DIST_DIR/python"/avdag-*.tar.gz)
shopt -u nullglob
[ "${#avdag_whls[@]}" -eq 1 ] || { ls -la "$DIST_DIR/python"; die "expected 1 avdag wheel, got ${#avdag_whls[@]}"; }
[ "${#avdag_sdists[@]}" -eq 1 ] || { ls -la "$DIST_DIR/python"; die "expected 1 avdag sdist, got ${#avdag_sdists[@]}"; }
AVDAG_WHL="${avdag_whls[0]}"
AVDAG_SDIST="${avdag_sdists[0]}"
[ "$(basename "$AVDAG_WHL")" = "avdag-${AVDAG_VERSION}-py3-none-any.whl" ] \
  || die "avdag wheel name mismatch: $(basename "$AVDAG_WHL")"
log "avdag wheel=$(basename "$AVDAG_WHL") size=$(stat -c%s "$AVDAG_WHL")  sdist=$(basename "$AVDAG_SDIST") size=$(stat -c%s "$AVDAG_SDIST")"

unzip -tq "$AVDAG_WHL" >"$LOG_DIR/avdag_wheel_zip_test.log" 2>&1 || { cat "$LOG_DIR/avdag_wheel_zip_test.log"; die "avdag wheel zip test failed"; }
unzip -Z1 "$AVDAG_WHL" >"$LOG_DIR/avdag_wheel-filelist.txt"
tar -tzf "$AVDAG_SDIST" >"$LOG_DIR/avdag_sdist-filelist.txt"
( find avdag -type f -name '*.py' | LC_ALL=C sort ) >"$WORK_DIR/avdag_source_py_files.txt"
MISSING=0
while IFS= read -r rel; do
  [ -n "$rel" ] || continue
  if ! grep -Fxq "$rel" "$LOG_DIR/avdag_wheel-filelist.txt"; then
    echo "  MISSING from avdag wheel: $rel"
    MISSING=$((MISSING + 1))
  fi
done <"$WORK_DIR/avdag_source_py_files.txt"
[ "$MISSING" -eq 0 ] || die "avdag wheel missing $MISSING source .py files"
for suffix in 'METADATA' 'WHEEL' 'RECORD'; do
  grep -q "\.dist-info/${suffix}$" "$LOG_DIR/avdag_wheel-filelist.txt" || die "avdag wheel missing dist-info/${suffix}"
done
for must in 'pyproject.toml' 'README.md' 'avdag/__init__.py' 'avdag/verifier.py'; do
  grep -q "/${must}$" "$LOG_DIR/avdag_sdist-filelist.txt" || die "avdag sdist missing $must"
done
unzip -p "$AVDAG_WHL" '*.dist-info/METADATA' >"$LOG_DIR/avdag_METADATA.txt"
unzip -p "$AVDAG_WHL" '*.dist-info/WHEEL' >"$LOG_DIR/avdag_WHEEL.txt"
grep -E '^(Name|Version|Requires-Python|Requires-Dist): ' "$LOG_DIR/avdag_METADATA.txt" | sed 's/^/  /'
grep -q '^Name: avdag$' "$LOG_DIR/avdag_METADATA.txt" || die "avdag wheel Name mismatch"
grep -q "^Version: ${AVDAG_VERSION}$" "$LOG_DIR/avdag_METADATA.txt" || die "avdag wheel Version mismatch"
grep -q '^Tag: py3-none-any$' "$LOG_DIR/avdag_WHEEL.txt" || die "avdag wheel tag mismatch"
log "PASS: avdag wheel/sdist contents and metadata verified"

echo "==== 4. avdag isolated venv smoke (load_task / DAG / verify_task) ===="
python3 -m venv "$VENV_DIR" || die "avdag venv creation failed"
VENV_PY="$VENV_DIR/bin/python"
"$VENV_PY" -m pip install --quiet --disable-pip-version-check --upgrade pip \
  || die "avdag venv pip upgrade failed"
"$VENV_PY" -m pip install --quiet --disable-pip-version-check --no-deps "$AVDAG_WHL" \
  >"$LOG_DIR/avdag_smoke_install.log" 2>&1 \
  || { cat "$LOG_DIR/avdag_smoke_install.log"; die "pip install avdag wheel failed"; }
"$VENV_PY" -m pip install --quiet --disable-pip-version-check "PyYAML>=6.0.1" numpy \
  >"$LOG_DIR/avdag_smoke_deps.log" 2>&1 \
  || { cat "$LOG_DIR/avdag_smoke_deps.log"; die "install avdag smoke deps failed"; }
set +e
"$VENV_PY" - "$WORK_DIR/avdag_smoke" >"$LOG_DIR/avdag_smoke.log" 2>&1 <<'PY'
import json
import sys
from pathlib import Path

import avdag
from avdag import load_task, verify_task
from avdag.dag import DAG

work = Path(sys.argv[1])
work.mkdir(parents=True, exist_ok=True)
task_path = work / "task.yaml"
trace_path = work / "trace.json"
task_path.write_text(
    "task_id: smoke_task\n"
    "nodes:\n"
    "  - id: step1\n"
    "    name: open_settings\n"
    "    condition:\n"
    "      type: text_match\n"
    "      params:\n"
    "        any: ['Open']\n"
    "success:\n"
    "  any_of: ['step1']\n",
    encoding="utf-8",
)
trace_path.write_text(
    json.dumps([
        {"text": "Open settings app", "action": "click", "timestamp": 1},
        {"text": "Settings home", "action": "none", "timestamp": 2},
    ]),
    encoding="utf-8",
)

task = load_task(str(task_path))
assert task.task_id == "smoke_task"
assert [n.id for n in task.nodes] == ["step1"]
dag = DAG(task.nodes)
assert dag.topo_order() == ["step1"], dag.topo_order()
assert dag.sinks() == ["step1"], dag.sinks()

result = verify_task(str(task_path), str(trace_path))
assert result.ok is True, result
assert result.matched and result.matched[0].node_id == "step1", result
assert result.total_score >= 10, result
print(f"PASS: avdag {getattr(avdag, '__version__', '0.0.1')} load_task/DAG/verify_task ok=True matched={len(result.matched)} score={result.total_score}")
PY
rc=$?
set -e
cat "$LOG_DIR/avdag_smoke.log" | sed 's/^/  /'
[ "$rc" -eq 0 ] || { cat "$LOG_DIR/avdag_smoke.log"; die "avdag smoke failed (rc=$rc)"; }
grep -q '^PASS: avdag .* load_task/DAG/verify_task ok=True' "$LOG_DIR/avdag_smoke.log" || die "avdag smoke marker missing"
"$VENV_PY" -m pip freeze >"$LOG_DIR/avdag_pip_freeze.txt"

echo "==== 5. compileall Python runner trees + source archive ===="
cd "$SRC_DIR"
set +e
python3 -m compileall -q -f runner agent_rr phone_runner utils >"$LOG_DIR/compileall_runner.log" 2>&1
rc=$?
set -e
[ "$rc" -eq 0 ] || { cat "$LOG_DIR/compileall_runner.log"; die "compileall runner trees failed (rc=$rc)"; }
PYC_COUNT="$(find runner agent_rr phone_runner utils -type f -name '*.pyc' | wc -l | tr -d ' ')"
[ "$PYC_COUNT" -ge 20 ] || die "only $PYC_COUNT pyc files from runner trees"
echo "PASS: compileall runner/agent_rr/phone_runner/utils generated $PYC_COUNT .pyc files" | tee -a "$LOG_DIR/compileall_runner.log" | sed 's/^/  /'

RUNNER_ARCHIVE="$DIST_DIR/MobiAgent-python-runner-${SHORT}.tar.gz"
git archive --format=tar.gz --prefix="MobiAgent-${SHORT}/" -o "$RUNNER_ARCHIVE" HEAD \
  runner agent_rr phone_runner utils requirements.txt requirements_simple.txt README.md README_zh.md \
  || die "git archive runner trees failed"
tar -tzf "$RUNNER_ARCHIVE" >"$LOG_DIR/runner_archive-filelist.txt"
for prefix in 'runner/' 'agent_rr/' 'phone_runner/' 'utils/'; do
  grep -q "/${prefix}" "$LOG_DIR/runner_archive-filelist.txt" || die "runner archive missing ${prefix}"
done
grep -q "/requirements.txt$" "$LOG_DIR/runner_archive-filelist.txt" || die "runner archive missing requirements.txt"
log "runner archive=$(basename "$RUNNER_ARCHIVE") size=$(stat -c%s "$RUNNER_ARCHIVE")"

echo "==== 6. collect artifacts ===="
cp "$AVDAG_WHL" "$AVDAG_SDIST" "$RUNNER_ARCHIVE" "$ART_DIR/"
cp "$LOG_DIR/android_gradle.log" "$LOG_DIR/apk_badging.txt" "$LOG_DIR/apk_contents.txt" \
   "$LOG_DIR/apk_signer.log" "$LOG_DIR/apk_zipalign.log" \
   "$LOG_DIR/avdag_build.log" "$LOG_DIR/avdag_wheel-filelist.txt" "$LOG_DIR/avdag_sdist-filelist.txt" \
   "$LOG_DIR/avdag_METADATA.txt" "$LOG_DIR/avdag_WHEEL.txt" \
   "$LOG_DIR/avdag_smoke_install.log" "$LOG_DIR/avdag_smoke.log" "$LOG_DIR/avdag_pip_freeze.txt" \
   "$LOG_DIR/compileall_runner.log" "$LOG_DIR/runner_archive-filelist.txt" "$ART_DIR/"
cat >"$ART_DIR/build-info.txt" <<EOF
project=IPADS-SAI/MobiAgent
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
android_version=${APP_VERSION}
avdag_version=${AVDAG_VERSION}
artifact_apk=$(basename "$APK_ART")
artifact_avdag_wheel=$(basename "$AVDAG_WHL")
artifact_avdag_sdist=$(basename "$AVDAG_SDIST")
artifact_python_runner=$(basename "$RUNNER_ARCHIVE")
android_build=Gradle 8.14 wrapper (gradle-wrapper.jar) assembleDebug, AGP 8.3.0, compileSdk 34, minSdk 26, JDK 17
android_validation=unzip -t + aapt2 dump badging (com.mobi.agent/versionName ${APP_VERSION}/minSdk 26/targetSdk 34) + apksigner verify + zipalign -c 4
python_avdag_build=python -m build (setuptools wheel + sdist)
python_avdag_smoke=isolated venv install --no-deps + PyYAML/numpy; load_task, DAG, verify_task ok=True
python_runner_compileall_pyc=${PYC_COUNT}
python=$(python3 --version 2>&1)
java=$(java -version 2>&1 | sed -n '1p')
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
echo "PASS: MobiAgent Android APK ${APP_VERSION} + MobiFlow avdag ${AVDAG_VERSION} + runner archive built and validated (commit=${COMMIT})"
