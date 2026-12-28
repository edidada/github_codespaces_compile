#!/bin/bash
# Mobile-Agent（阿里 X-PLUG/MobileAgent）Linux latest 构建脚本。
#
# 上游主体是研究仓库（多个版本目录），唯一带真实打包元数据的是
# Mobile-Agent-v3.5/android_world_v3.5（android_world 0.1.0，setup.py 在 build_py
# 阶段调用 grpcio-tools 1.71.0 生成 information_retrieval proto 绑定）。
# 同时构建 Mobile-Agent-v3.5 源码归档并运行 Mobile-Agent-v3.5/mobile_use 的上游单测
# （test_parse_action.py / test_screenshot.py，均可在无设备/无 torch 环境运行）。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='mobile_agent'
REPO_URL="${MOBILE_AGENT_REPO_URL:-https://github.com/X-PLUG/MobileAgent.git}"
REF="${MOBILE_AGENT_REF:-main}"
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

echo "==== 1. clone source ===="
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$REF" "$REPO_URL" "$SRC_DIR" \
  || die "git clone failed: $REPO_URL @ $REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT="${COMMIT:0:12}"
log "ref=$REF commit=$COMMIT"

MOBILE_AGENT_DIR="$SRC_DIR/Mobile-Agent-v3.5"
PKG_DIR="$MOBILE_AGENT_DIR/android_world_v3.5"
[ -d "$MOBILE_AGENT_DIR/mobile_use" ] || die "missing Mobile-Agent-v3.5/mobile_use"
[ -f "$PKG_DIR/setup.py" ] || die "missing Mobile-Agent-v3.5/android_world_v3.5/setup.py"
[ -f "$PKG_DIR/pyproject.toml" ] || die "missing Mobile-Agent-v3.5/android_world_v3.5/pyproject.toml"

VERSION="$(sed -n 's/^version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$PKG_DIR/pyproject.toml" | sed -n '1p')"
[ -n "$VERSION" ] || VERSION="$(sed -n "s/^__version__ = '\(.*\)'/\1/p" "$PKG_DIR/android_world/__init__.py" | sed -n '1p')"
[ -n "$VERSION" ] || die "cannot determine android_world version"
log "android_world version=$VERSION"

echo "==== 2. archive Mobile-Agent-v3.5 source snapshot ===="
SOURCE_ARCHIVE="$DIST_DIR/Mobile-Agent-v3.5-${SHORT}.tar.gz"
git archive --format=tar.gz --prefix="Mobile-Agent-v3.5/" -o "$SOURCE_ARCHIVE" HEAD:Mobile-Agent-v3.5 \
  || die "git archive Mobile-Agent-v3.5 failed"
tar -tzf "$SOURCE_ARCHIVE" >"$LOG_DIR/mobile-agent-v3.5-filelist.txt"
grep -Fxq 'Mobile-Agent-v3.5/mobile_use/run_gui_owl_1_5_for_mobile.py' "$LOG_DIR/mobile-agent-v3.5-filelist.txt" \
  || die "source archive missing mobile_use runner"
grep -Fxq 'Mobile-Agent-v3.5/android_world_v3.5/setup.py' "$LOG_DIR/mobile-agent-v3.5-filelist.txt" \
  || die "source archive missing android_world setup.py"
log "source archive=$(basename "$SOURCE_ARCHIVE") size=$(stat -c%s "$SOURCE_ARCHIVE")"

echo "==== 3. prepare android_world packaging compatibility shim ===="
cd "$PKG_DIR"
( find android_world -type f -name '*.py' | LC_ALL=C sort ) >"$WORK_DIR/original_py_files.txt"
ORIG_PY_COUNT="$(wc -l <"$WORK_DIR/original_py_files.txt" | tr -d ' ')"
log "original android_world python files=$ORIG_PY_COUNT"

# 上游 android_world 子目录采用 PEP 420 namespace package（没有 __init__.py），而
# setup.py 用 setuptools.find_packages()；pyproject 又显式写死 packages=["android_world"]
# 会覆盖 setup.py 的包列表，导致普通 wheel 只收录顶层文件、缺少全部子包。
# 这里补齐 namespace 子目录的 __init__.py 并移除 pyproject 中仅顶层包的声明，
# 让上游 setup.py 的 find_packages() 把所有 android_world 子包完整打进 wheel/sdist。
python3 - "$PKG_DIR" >"$LOG_DIR/packaging_patch.log" 2>&1 <<'PY'
import sys
from pathlib import Path

pkg_dir = Path(sys.argv[1]).resolve()
root = pkg_dir / "android_world"
if not root.is_dir():
    raise SystemExit(f"missing android_world package dir: {root}")

added = []
for directory in sorted([root] + [p for p in root.rglob("*") if p.is_dir()]):
    if "__pycache__" in directory.parts:
        continue
    init = directory / "__init__.py"
    if not init.exists():
        init.write_text("", encoding="utf-8")
        added.append(directory.relative_to(pkg_dir).as_posix())
print(f"added empty __init__.py to {len(added)} namespace directories")
for item in added[:20]:
    print(f"  + {item}")
if len(added) > 20:
    print(f"  ... and {len(added) - 20} more")

pyproject = pkg_dir / "pyproject.toml"
text = pyproject.read_text(encoding="utf-8")
out = []
skip = False
removed_headers = []
for line in text.splitlines(keepends=True):
    stripped = line.strip()
    if line.startswith("["):
        skip = stripped in {"[tool.setuptools]", "[tool.setuptools.package-dir]"}
        if skip:
            removed_headers.append(stripped)
    if not skip:
        out.append(line)
new_text = "".join(out)
if not removed_headers:
    raise SystemExit("expected [tool.setuptools] declarations in upstream pyproject.toml")
if "[tool.setuptools]" in new_text:
    raise SystemExit("failed to remove [tool.setuptools] from staged pyproject.toml")
pyproject.write_text(new_text, encoding="utf-8")
print("removed pyproject sections: " + ", ".join(removed_headers))
print("setup.py find_packages() now controls the discovered android_world subpackages")
PY
cat "$LOG_DIR/packaging_patch.log" | sed 's/^/  /'
grep -q '^added empty __init__.py to ' "$LOG_DIR/packaging_patch.log" || die "packaging shim did not run"

echo "==== 4. build android_world wheel + sdist ===="
python3 -m pip install --quiet --disable-pip-version-check --upgrade pip \
  || die "pip upgrade failed"
python3 -m pip install --quiet --disable-pip-version-check \
  "setuptools<81" wheel build "grpcio-tools==1.71.0" "protobuf==5.29.5" \
  || die "build dependencies installation failed"
set +e
python3 -m build --no-isolation --outdir "$DIST_DIR" >"$LOG_DIR/build.log" 2>&1
rc=$?
set -e
tail -n 80 "$LOG_DIR/build.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  echo "---- build.log tail ----"
  tail -n 160 "$LOG_DIR/build.log"
  die "python -m build failed (rc=$rc)"
fi

echo "==== 5. verify wheel / sdist contents ===="
shopt -s nullglob
whls=("$DIST_DIR"/android_world-*.whl)
sdists=("$DIST_DIR"/android_world-*.tar.gz)
shopt -u nullglob
[ "${#whls[@]}" -eq 1 ] || { ls -la "$DIST_DIR"; die "expected 1 wheel, got ${#whls[@]}"; }
[ "${#sdists[@]}" -eq 1 ] || { ls -la "$DIST_DIR"; die "expected 1 sdist, got ${#sdists[@]}"; }
WHL="${whls[0]}"
SDIST="${sdists[0]}"
EXPECT_WHL="android_world-${VERSION}-py3-none-any.whl"
[ "$(basename "$WHL")" = "$EXPECT_WHL" ] || die "wheel name $(basename "$WHL") != $EXPECT_WHL"
log "wheel=$(basename "$WHL") size=$(stat -c%s "$WHL")  sdist=$(basename "$SDIST") size=$(stat -c%s "$SDIST")"

unzip -tq "$WHL" >"$LOG_DIR/wheel_zip_test.log" 2>&1 || { tail -n 20 "$LOG_DIR/wheel_zip_test.log"; die "wheel zip integrity failed"; }
unzip -Z1 "$WHL" >"$LOG_DIR/wheel-filelist.txt"
tar -tzf "$SDIST" >"$LOG_DIR/sdist-filelist.txt"

MISSING=0
while IFS= read -r rel; do
  [ -n "$rel" ] || continue
  if ! grep -Fxq "$rel" "$LOG_DIR/wheel-filelist.txt"; then
    echo "  MISSING from wheel: $rel"
    MISSING=$((MISSING + 1))
  fi
done <"$WORK_DIR/original_py_files.txt"
[ "$MISSING" -eq 0 ] || die "wheel is missing $MISSING original android_world .py files"
log "PASS: wheel contains all $ORIG_PY_COUNT original android_world .py files (all subpackages included)"

for must in \
  'android_world/__init__.py' \
  'android_world/task_evals/information_retrieval/proto/state.proto' \
  'android_world/task_evals/information_retrieval/proto/task.proto' \
  'android_world/task_evals/information_retrieval/proto/state_pb2.py' \
  'android_world/task_evals/information_retrieval/proto/task_pb2.py' \
  'android_world/task_evals/information_retrieval/proto/state_pb2_grpc.py' \
  'android_world/task_evals/information_retrieval/proto/task_pb2_grpc.py'; do
  grep -Fxq "$must" "$LOG_DIR/wheel-filelist.txt" || die "wheel missing $must"
done
for suffix in 'METADATA' 'WHEEL' 'RECORD'; do
  grep -q "\.dist-info/${suffix}$" "$LOG_DIR/wheel-filelist.txt" || die "wheel missing dist-info/${suffix}"
done
for must in 'pyproject.toml' 'setup.py' \
  'android_world/task_evals/information_retrieval/proto/state.proto' \
  'android_world/task_evals/information_retrieval/proto/task.proto'; do
  grep -q "/${must}$" "$LOG_DIR/sdist-filelist.txt" || die "sdist missing $must"
done
log "PASS: wheel contains proto sources + generated pb2 bindings, sdist contains build metadata + protos"

unzip -p "$WHL" '*.dist-info/METADATA' >"$LOG_DIR/METADATA.txt"
unzip -p "$WHL" '*.dist-info/WHEEL' >"$LOG_DIR/WHEEL.txt"
grep -E '^(Name|Version|Requires-Python): ' "$LOG_DIR/METADATA.txt" | sed 's/^/  /'
grep -E '^(Wheel-Version|Generator|Root-Is-Purelib|Tag): ' "$LOG_DIR/WHEEL.txt" | sed 's/^/  /'
grep -q '^Name: android_world$' "$LOG_DIR/METADATA.txt" || die "wheel Name is not android_world"
grep -q "^Version: ${VERSION}$" "$LOG_DIR/METADATA.txt" || die "wheel Version mismatch"
grep -q '^Tag: py3-none-any$' "$LOG_DIR/WHEEL.txt" || die "wheel is not py3-none-any"
log "PASS: wheel metadata verified"

echo "==== 6. isolated venv smoke: install + proto roundtrip ===="
python3 -m venv "$VENV_DIR" || die "venv creation failed"
VENV_PY="$VENV_DIR/bin/python"
"$VENV_PY" -m pip install --quiet --disable-pip-version-check --upgrade pip \
  || die "venv pip upgrade failed"
set +e
"$VENV_PY" -m pip install --quiet --disable-pip-version-check --no-deps "$WHL" >"$LOG_DIR/smoke_install.log" 2>&1
rc=$?
set -e
[ "$rc" -eq 0 ] || { cat "$LOG_DIR/smoke_install.log"; die "pip install wheel --no-deps failed"; }
"$VENV_PY" -m pip install --quiet --disable-pip-version-check "protobuf==5.29.5" "grpcio==1.71.0" \
  || die "protobuf/grpcio smoke dependency installation failed"
set +e
"$VENV_PY" - >"$LOG_DIR/smoke_proto_import.log" 2>&1 <<'PY'
import android_world
from android_world.task_evals.information_retrieval.proto import (
    state_pb2,
    state_pb2_grpc,
    task_pb2,
    task_pb2_grpc,
)

print("android_world", android_world.__version__, "loaded from", android_world.__file__)
assert android_world.__version__ == "0.1.0"
state = state_pb2.State()
state.notes_app.notes.add(folder="inbox", title="smoke", body="hello")
raw = state.SerializeToString()
parsed = state_pb2.State()
parsed.ParseFromString(raw)
assert parsed.notes_app.notes[0].title == "smoke"

task = task_pb2.Task(name="smoke-task", prompt="open settings", complexity=1)
task_raw = task.SerializeToString()
task_parsed = task_pb2.Task()
task_parsed.ParseFromString(task_raw)
assert task_parsed.name == "smoke-task"
assert task_parsed.prompt == "open settings"

assert hasattr(state_pb2_grpc, "StateServiceStub") or dir(state_pb2_grpc)
assert hasattr(task_pb2_grpc, "TaskServiceStub") or dir(task_pb2_grpc)
print("PASS: android_world package + generated protobuf modules import and roundtrip serialize")
PY
rc=$?
set -e
cat "$LOG_DIR/smoke_proto_import.log" | sed 's/^/  /'
[ "$rc" -eq 0 ] || die "proto smoke failed (rc=$rc)"
grep -q '^PASS: android_world package' "$LOG_DIR/smoke_proto_import.log" || die "proto smoke did not pass"

echo "==== 7. mobile_use upstream unit tests ===="
"$VENV_PY" -m pip install --quiet --disable-pip-version-check pillow numpy openai \
  || die "mobile_use test dependency installation failed"
set +e
( cd "$MOBILE_AGENT_DIR/mobile_use" && "$VENV_PY" -m unittest test_parse_action test_screenshot -v ) \
  >"$LOG_DIR/mobile_use_unittest.log" 2>&1
rc=$?
set -e
tail -n 35 "$LOG_DIR/mobile_use_unittest.log" | sed 's/^/  /'
[ "$rc" -eq 0 ] || { cat "$LOG_DIR/mobile_use_unittest.log"; die "mobile_use unittest failed (rc=$rc)"; }
grep -Eq '^Ran 15 tests? in ' "$LOG_DIR/mobile_use_unittest.log" || die "expected 15 mobile_use tests to run"
grep -q '^OK$' "$LOG_DIR/mobile_use_unittest.log" || die "mobile_use unittest summary is not OK"
log "PASS: mobile_use test_parse_action + test_screenshot (15 tests) passed"
"$VENV_PY" -m pip freeze >"$LOG_DIR/pip_freeze.txt"

echo "==== 8. archive artifacts ===="
cp "$WHL" "$SDIST" "$SOURCE_ARCHIVE" "$ART_DIR/"
cp "$LOG_DIR/build.log" "$LOG_DIR/packaging_patch.log" \
   "$LOG_DIR/wheel-filelist.txt" "$LOG_DIR/sdist-filelist.txt" "$LOG_DIR/METADATA.txt" "$LOG_DIR/WHEEL.txt" \
   "$LOG_DIR/mobile-agent-v3.5-filelist.txt" \
   "$LOG_DIR/smoke_install.log" "$LOG_DIR/smoke_proto_import.log" "$LOG_DIR/mobile_use_unittest.log" \
   "$LOG_DIR/pip_freeze.txt" "$ART_DIR/"
cat >"$ART_DIR/build-info.txt" <<EOF
project=X-PLUG/MobileAgent (Mobile-Agent v3.5)
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
version=${VERSION}
build_backend=setuptools.build_meta (android_world setup.py + grpcio-tools protoc)
build_command=python -m build --no-isolation --outdir dist
artifact_wheel=$(basename "$WHL")
artifact_sdist=$(basename "$SDIST")
artifact_source_snapshot=$(basename "$SOURCE_ARCHIVE")
original_python_files=${ORIG_PY_COUNT}
packaging_shim=added empty __init__.py to namespace dirs and removed pyproject packages override so all android_world subpackages are included
smoke=isolated venv install --no-deps + protobuf==5.29.5, import android_world and generated pb2 roundtrip, mobile_use unittest 15 tests passed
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
echo "PASS: Mobile-Agent android_world ${VERSION} + Mobile-Agent-v3.5 snapshot built and validated (commit=${COMMIT})"
