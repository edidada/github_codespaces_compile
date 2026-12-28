#!/bin/bash
# LangGraph（langchain-ai/langgraph）Linux latest 构建脚本。
#
# 上游是 MIT 许可的 monorepo，libs/ 下包含 8 个带真实 pyproject.toml 的 Python 包：
#   langgraph / langgraph-checkpoint / langgraph-checkpoint-sqlite /
#   langgraph-checkpoint-postgres / langgraph-checkpoint-conformance /
#   langgraph-prebuilt / langgraph-sdk / langgraph-cli
# 全部使用 Hatchling 构建后端（sdk-py 与 cli 的版本号由 hatch version path 动态读取）。
# 脚本依次构建每个包的 wheel + sdist，校验元数据与源码完整性，归档完整仓库源码，
# 再在隔离 venv 中安装 8 个本地 wheel，运行 StateGraph、SqliteSaver、
# checkpoint-conformance 与 CLI 冒烟测试。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='langgraph'
REPO_URL="${LANGGRAPH_REPO_URL:-https://github.com/langchain-ai/langgraph.git}"
REF="${LANGGRAPH_REF:-main}"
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
LICENSE="$(sed -n 's/^[[:space:]]*SPDX-License-Identifier:[[:space:]]*//p' LICENSE | sed -n '1p')"
log "ref=$REF commit=$COMMIT license=${LICENSE:-?}"
[ -f LICENSE ] || die "missing upstream LICENSE"
[ -d libs/langgraph ] || die "missing libs/langgraph"

echo "==== 2. archive full source snapshot ===="
SOURCE_ARCHIVE="$DIST_DIR/langgraph-${SHORT}-source.tar.gz"
git archive --format=tar.gz --prefix="langgraph-${SHORT}/" -o "$SOURCE_ARCHIVE" HEAD \
  || die "git archive failed"
tar -tzf "$SOURCE_ARCHIVE" >"$LOG_DIR/source-filelist.txt"
for must in 'langgraph-'"$SHORT"'/libs/langgraph/pyproject.toml' \
            'langgraph-'"$SHORT"'/libs/checkpoint/pyproject.toml' \
            'langgraph-'"$SHORT"'/libs/checkpoint-sqlite/pyproject.toml' \
            'langgraph-'"$SHORT"'/libs/checkpoint-postgres/pyproject.toml' \
            'langgraph-'"$SHORT"'/libs/checkpoint-conformance/pyproject.toml' \
            'langgraph-'"$SHORT"'/libs/prebuilt/pyproject.toml' \
            'langgraph-'"$SHORT"'/libs/sdk-py/pyproject.toml' \
            'langgraph-'"$SHORT"'/libs/cli/pyproject.toml'; do
  grep -Fxq "$must" "$LOG_DIR/source-filelist.txt" || die "source archive missing $must"
done
log "source archive=$(basename "$SOURCE_ARCHIVE") size=$(stat -c%s "$SOURCE_ARCHIVE")"

echo "==== 3. build all libs/* Python distributions ===="
python3 -m pip install --quiet --disable-pip-version-check --upgrade pip build hatchling \
  || die "pip install build toolchain failed"
python3 -m pip --version
python3 -m pip show hatchling | sed -n '1,3p'

PACKAGE_LIBS=(
  langgraph
  checkpoint
  checkpoint-sqlite
  checkpoint-postgres
  checkpoint-conformance
  prebuilt
  sdk-py
  cli
)
: >"$LOG_DIR/build.log"
for lib in "${PACKAGE_LIBS[@]}"; do
  pkg="$SRC_DIR/libs/$lib"
  [ -f "$pkg/pyproject.toml" ] || die "missing libs/$lib/pyproject.toml"
  log "building libs/$lib"
  set +e
  python3 -m build --no-isolation --outdir "$DIST_DIR" "$pkg" >"$LOG_DIR/build_${lib}.log" 2>&1
  rc=$?
  set -e
  {
    echo "===== libs/$lib build rc=$rc ====="
    tail -n 25 "$LOG_DIR/build_${lib}.log"
  } >>"$LOG_DIR/build.log"
  if [ "$rc" -ne 0 ]; then
    cat "$LOG_DIR/build_${lib}.log"
    die "python -m build failed for libs/$lib (rc=$rc)"
  fi
done
log "built packages: ${#PACKAGE_LIBS[@]}"

echo "==== 4. verify wheels / sdists metadata + payload ===="
set +e
python3 - "$DIST_DIR" "$SRC_DIR" "$LOG_DIR" <<'PY'
import email
import pathlib
import re
import sys
import tarfile
import tomllib
import zipfile

dist_dir = pathlib.Path(sys.argv[1]).resolve()
src_dir = pathlib.Path(sys.argv[2]).resolve()
log_dir = pathlib.Path(sys.argv[3]).resolve()

# (libs/<dir>, package payload dir relative to the project root)
LIBS = [
    ("langgraph", "langgraph"),
    ("checkpoint", "langgraph"),
    ("checkpoint-sqlite", "langgraph"),
    ("checkpoint-postgres", "langgraph"),
    ("checkpoint-conformance", "langgraph/checkpoint/conformance"),
    ("prebuilt", "langgraph/prebuilt"),
    ("sdk-py", "langgraph_sdk"),
    ("cli", "langgraph_cli"),
]

def norm_name(name: str) -> str:
    return re.sub(r"[-_.]+", "_", name).lower()

def resolve_version(proj_root: pathlib.Path, pyproject: dict, project: dict) -> str:
    if "version" in project:
        return project["version"]
    dyn = project.get("dynamic") or []
    if "version" not in dyn:
        raise AssertionError(f"{proj_root.name}: no version and not dynamic")
    version_path = pyproject["tool"]["hatch"]["version"]["path"]
    text = (proj_root / version_path).read_text(encoding="utf-8")
    m = re.search(r"__version__\s*=\s*[\"']([^\"']+)[\"']", text)
    if not m:
        raise AssertionError(f"cannot read __version__ from {version_path}")
    return m.group(1)

versions = []
matched_wheels = []
matched_sdists = []

for lib, pkg_rel in LIBS:
    proj_root = src_dir / "libs" / lib
    pyproject_path = proj_root / "pyproject.toml"
    pyproject = tomllib.loads(pyproject_path.read_text(encoding="utf-8"))
    project = pyproject["project"]
    name = project["name"]
    version = resolve_version(proj_root, pyproject, project)
    requires_python = project.get("requires-python")
    assert requires_python == ">=3.11", (name, requires_python)
    backend = pyproject["build-system"]["build-backend"]
    assert backend == "hatchling.build", (name, backend)

    norm = norm_name(name)
    whls = sorted(dist_dir.glob(f"{norm}-{version}-*.whl"))
    assert len(whls) == 1, f"{name} {version}: expected 1 wheel, found {[p.name for p in whls]}"
    whl = whls[0]
    assert whl.name.endswith("-py3-none-any.whl"), whl.name
    sdists = sorted(
        set(dist_dir.glob(f"{norm}-{version}.tar.gz"))
        | set(dist_dir.glob(f"{name}-{version}.tar.gz"))
    )
    assert len(sdists) == 1, f"{name} {version}: expected 1 sdist, found {[p.name for p in sdists]}"
    sdist = sdists[0]
    matched_wheels.append(whl.name)
    matched_sdists.append(sdist.name)

    pkg_root = proj_root / pkg_rel
    assert pkg_root.is_dir(), f"missing package dir {pkg_root}"
    src_files = sorted(
        p.relative_to(pkg_root).as_posix()
        for p in pkg_root.rglob("*")
        if p.is_file() and "__pycache__" not in p.parts and not p.name.endswith(".pyc")
    )
    assert src_files, f"no source files in {pkg_root}"

    # ---- wheel ----
    with zipfile.ZipFile(whl) as zf:
        bad = zf.testzip()
        assert bad is None, f"{whl.name}: corrupt zip entry {bad}"
        wnames = [n for n in zf.namelist() if not n.endswith("/")]
        wset = set(wnames)
        dist_infos = {n.split("/", 1)[0] for n in wnames if ".dist-info/" in n}
        assert len(dist_infos) == 1, (whl.name, dist_infos)
        di = next(iter(dist_infos))
        for suffix in ("METADATA", "WHEEL", "RECORD"):
            assert f"{di}/{suffix}" in wset, f"{whl.name}: missing {di}/{suffix}"
        meta = email.message_from_bytes(zf.read(f"{di}/METADATA"))
        wheel_meta = email.message_from_bytes(zf.read(f"{di}/WHEEL"))
        record = zf.read(f"{di}/RECORD").decode("utf-8")
        assert meta["Name"] == name, (whl.name, meta["Name"], name)
        assert meta["Version"] == version, (whl.name, meta["Version"], version)
        assert (meta["Requires-Python"] or "").replace(" ", "") == ">=3.11", meta["Requires-Python"]
        tags = wheel_meta.get_all("Tag") or []
        assert "py3-none-any" in tags, (whl.name, tags)
        missing_full = []
        missing_rel = []
        for rel in src_files:
            full = f"{pkg_rel}/{rel}"
            if full not in wset:
                missing_full.append(full)
                missing_rel.append(rel)
        assert not missing_full, (
            f"{whl.name}: wheel missing {len(missing_full)}/{len(src_files)} source files, "
            f"first={missing_full[:5]}"
        )
        for required in ("METADATA", "WHEEL", "RECORD"):
            assert required in record, f"{whl.name}: RECORD missing {required}"
        (log_dir / f"METADATA_{lib}.txt").write_bytes(zf.read(f"{di}/METADATA"))
        (log_dir / f"WHEEL_{lib}.txt").write_bytes(zf.read(f"{di}/WHEEL"))

    (log_dir / f"wheel-filelist_{lib}.txt").write_text(
        "\n".join(sorted(wnames)) + "\n", encoding="utf-8"
    )

    # ---- sdist ----
    with tarfile.open(sdist, "r:gz") as tf:
        smembers = [m for m in tf.getmembers() if m.isfile()]
        snames = [m.name for m in smembers]
        assert snames, f"{sdist.name}: empty sdist"
        tops = {n.split("/", 1)[0] for n in snames}
        assert len(tops) == 1, (sdist.name, tops)
        top = next(iter(tops))
        relnames = {n.split("/", 1)[1] for n in snames if "/" in n}
        assert "pyproject.toml" in relnames, f"{sdist.name}: missing pyproject.toml"
        assert "README.md" in relnames, f"{sdist.name}: missing README.md"
        missing_sd = [
            f"{pkg_rel}/{rel}" for rel in src_files if f"{pkg_rel}/{rel}" not in relnames
        ]
        assert not missing_sd, (
            f"{sdist.name}: sdist missing {len(missing_sd)}/{len(src_files)} source files, "
            f"first={missing_sd[:5]}"
        )
    (log_dir / f"sdist-filelist_{lib}.txt").write_text(
        "\n".join(sorted(snames)) + "\n", encoding="utf-8"
    )

    versions.append((name, version))
    print(
        f"PASS {name} {version}: wheel={whl.name} ({whl.stat().st_size} bytes, "
        f"{len(wnames)} files, source={len(src_files)} files) "
        f"sdist={sdist.name} ({sdist.stat().st_size} bytes, {len(snames)} members)"
    )

all_whls = sorted(p.name for p in dist_dir.glob("*.whl"))
assert len(all_whls) == len(LIBS), f"unexpected wheel count: {all_whls}"
assert set(all_whls) == set(matched_wheels), (all_whls, matched_wheels)
all_tars = sorted(
    p.name for p in dist_dir.glob("*.tar.gz") if not p.name.endswith("-source.tar.gz")
)
assert len(all_tars) == len(LIBS), f"unexpected sdist count: {all_tars}"
assert set(all_tars) == set(matched_sdists), (all_tars, matched_sdists)

(log_dir / "versions.tsv").write_text(
    "\n".join(f"{n}\t{v}" for n, v in versions) + "\n", encoding="utf-8"
)
with (log_dir / "dist-manifest.tsv").open("w", encoding="utf-8") as fh:
    fh.write("library\tdistribution\tversion\twheel\tsdist\twheel_bytes\tsdist_bytes\tsource_files\n")
    for (lib, pkg_rel), (name, version) in zip(LIBS, versions):
        norm = norm_name(name)
        whl = dist_dir / next(p for p in matched_wheels if p.startswith(norm + "-"))
        sdist = dist_dir / next(
            p for p in matched_sdists
            if p.startswith(norm + "-") or p.startswith(name + "-")
        )
        pkg_root = src_dir / "libs" / lib / pkg_rel
        src_count = sum(
            1 for p in pkg_root.rglob("*")
            if p.is_file() and "__pycache__" not in p.parts and not p.name.endswith(".pyc")
        )
        fh.write(
            f"{lib}\t{name}\t{version}\t{whl.name}\t{sdist.name}\t"
            f"{whl.stat().st_size}\t{sdist.stat().st_size}\t{src_count}\n"
        )

print(f"PASS: {len(LIBS)} wheels + {len(LIBS)} sdists verified; metadata/payload complete")
PY
rc=$?
set -e
[ "$rc" -eq 0 ] || die "distribution verification failed (rc=$rc)"
cat "$LOG_DIR/dist-manifest.tsv" | sed 's/^/  /'
cat "$LOG_DIR/versions.tsv" | sed 's/^/  /'

echo "==== 5. isolated venv install + runtime smoke ===="
python3 -m venv "$VENV_DIR" || die "venv creation failed"
VENV_PY="$VENV_DIR/bin/python"
"$VENV_PY" -m pip install --quiet --disable-pip-version-check --upgrade pip \
  || die "venv pip upgrade failed"
# psycopg binary companion makes import of langgraph-checkpoint-postgres independent
# of host libpq availability (same psycopg version selected by dependency resolution).
set +e
"$VENV_PY" -m pip install --quiet --disable-pip-version-check "${DIST_DIR}"/*.whl \
  >"$LOG_DIR/smoke_install.log" 2>&1
rc=$?
set -e
tail -n 40 "$LOG_DIR/smoke_install.log" | sed 's/^/  /'
[ "$rc" -eq 0 ] || die "pip install local wheels failed (rc=$rc)"
"$VENV_PY" -m pip install --quiet --disable-pip-version-check "psycopg[binary]>=3.2.0" \
  >>"$LOG_DIR/smoke_install.log" 2>&1 || die "psycopg binary smoke dependency failed"
"$VENV_PY" -m pip freeze >"$LOG_DIR/pip_freeze.txt"

set +e
"$VENV_PY" - "$LOG_DIR/versions.tsv" >"$LOG_DIR/smoke_runtime.log" 2>&1 <<'PY'
import asyncio
import importlib.metadata as md
import pathlib
import sqlite3
import sys
from typing import TypedDict

versions = {}
for line in pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines():
    if line.strip():
        name, version = line.split("\t")
        versions[name] = version

for name, expected in versions.items():
    got = md.version(name)
    assert got == expected, f"{name}: installed {got} != built {expected}"
print(f"PASS: {len(versions)} local distributions installed at built versions")

from langgraph.graph import END, START, StateGraph
from langgraph.version import __version__ as langgraph_version

assert langgraph_version == versions["langgraph"], (langgraph_version, versions["langgraph"])

import langgraph_cli
import langgraph_sdk

assert langgraph_sdk.__version__ == versions["langgraph-sdk"], (
    langgraph_sdk.__version__,
    versions["langgraph-sdk"],
)
assert langgraph_cli.__version__ == versions["langgraph-cli"], (
    langgraph_cli.__version__,
    versions["langgraph-cli"],
)

from langgraph.checkpoint.conformance import checkpointer_test, validate
from langgraph.checkpoint.memory import InMemorySaver
from langgraph.checkpoint.postgres import PostgresSaver
from langgraph.checkpoint.postgres.aio import AsyncPostgresSaver
from langgraph.checkpoint.sqlite import SqliteSaver
from langgraph.prebuilt import ToolNode, create_react_agent, tools_condition

_ = (PostgresSaver, AsyncPostgresSaver, ToolNode, create_react_agent, tools_condition)
print(
    "PASS: imported core/checkpoint/sqlite/postgres/prebuilt/sdk/cli/conformance modules"
)


class State(TypedDict):
    count: int


def inc(state: State) -> dict:
    return {"count": state["count"] + 1}


def build_graph(checkpointer=None):
    builder = StateGraph(State)
    builder.add_node("inc", inc)
    builder.add_edge(START, "inc")
    builder.add_edge("inc", END)
    return builder.compile(checkpointer=checkpointer)


graph = build_graph()
out = graph.invoke({"count": 41})
assert out == {"count": 42}, out
print("PASS: StateGraph compiled and invoked (41 -> 42)")

conn = sqlite3.connect(":memory:", check_same_thread=False)
try:
    saver = SqliteSaver(conn)
    sgraph = build_graph(saver)
    config = {"configurable": {"thread_id": "langgraph-smoke"}}
    out2 = sgraph.invoke({"count": 5}, config)
    assert out2 == {"count": 6}, out2
    snapshot = sgraph.get_state(config)
    assert snapshot.values == {"count": 6}, snapshot.values
    listed = list(saver.list(config))
    assert listed, "SqliteSaver returned no checkpoints"
    print(f"PASS: SqliteSaver persisted roundtrip + {len(listed)} checkpoint(s)")
finally:
    conn.close()


@checkpointer_test(name="InMemorySaverSmoke")
async def memory_checkpointer():
    yield InMemorySaver()


report = asyncio.run(validate(memory_checkpointer))
report.print_report()
assert report.passed_all(), report.to_dict()
print("PASS: InMemorySaver passed langgraph-checkpoint-conformance suite")
print("PASS: runtime smoke complete")
PY
rc=$?
set -e
cat "$LOG_DIR/smoke_runtime.log" | sed 's/^/  /'
[ "$rc" -eq 0 ] || die "runtime smoke failed (rc=$rc)"
grep -q '^PASS: runtime smoke complete$' "$LOG_DIR/smoke_runtime.log" || die "runtime smoke marker missing"

echo "==== 6. CLI smoke ===="
CLI_VERSION="$(awk -F '\t' '$1=="langgraph-cli"{print $2}' "$LOG_DIR/versions.tsv")"
[ -n "$CLI_VERSION" ] || die "cannot read langgraph-cli version"
set +e
"$VENV_DIR/bin/langgraph" --version >"$LOG_DIR/cli_smoke.log" 2>&1
rc1=$?
"$VENV_DIR/bin/langgraph" --help >>"$LOG_DIR/cli_smoke.log" 2>&1
rc2=$?
set -e
cat "$LOG_DIR/cli_smoke.log" | sed 's/^/  /'
[ "$rc1" -eq 0 ] || die "langgraph --version failed (rc=$rc1)"
[ "$rc2" -eq 0 ] || die "langgraph --help failed (rc=$rc2)"
grep -Fq "version ${CLI_VERSION}" "$LOG_DIR/cli_smoke.log" \
  || die "CLI --version output does not contain version ${CLI_VERSION}"
log "PASS: langgraph CLI --version/--help verified"

echo "==== 7. collect artifacts ===="
cp "$DIST_DIR"/*.whl "$DIST_DIR"/*.tar.gz "$ART_DIR/"
cp "$LOG_DIR/versions.tsv" "$LOG_DIR/dist-manifest.tsv" "$LOG_DIR/build.log" \
   "$LOG_DIR"/build_*.log "$LOG_DIR/smoke_install.log" "$LOG_DIR/smoke_runtime.log" \
   "$LOG_DIR/cli_smoke.log" "$LOG_DIR/pip_freeze.txt" \
   "$LOG_DIR"/METADATA_*.txt "$LOG_DIR"/WHEEL_*.txt \
   "$LOG_DIR"/wheel-filelist_*.txt "$LOG_DIR"/sdist-filelist_*.txt \
   "$LOG_DIR/source-filelist.txt" "$ART_DIR/"

{
  echo "project=langchain-ai/langgraph"
  echo "repo_url=$REPO_URL"
  echo "ref=$REF"
  echo "commit=$COMMIT"
  echo "short_commit=$SHORT"
  echo "built_at_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "python=$(python3 --version)"
  echo "license=${LICENSE:-MIT}"
  echo "package_count=${#PACKAGE_LIBS[@]}"
  echo "source_archive=langgraph-${SHORT}-source.tar.gz"
  echo "packages:"
  awk -F '\t' '{print "  " $1 "==" $2}' "$LOG_DIR/versions.tsv"
} >"$ART_DIR/build-info.txt"
cp "$ART_DIR/build-info.txt" "$ART_DIR/VERSION.txt"

(
  cd "$ART_DIR"
  find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -printf '%f\n' \
    | LC_ALL=C sort | xargs -r sha256sum > sha256sums.txt
  sha256sum -c sha256sums.txt >"$LOG_DIR/sha256_check.log"
)
cat "$LOG_DIR/sha256_check.log" | sed 's/^/  /'

log "artifact count=$(find "$ART_DIR" -maxdepth 1 -type f | wc -l | tr -d ' ')"
ls -lh "$ART_DIR" | sed 's/^/  /'
echo "==== 8. done ===="
