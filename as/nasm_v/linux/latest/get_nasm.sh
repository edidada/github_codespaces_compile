#!/bin/bash
# Netwide Assembler（NASM）源码构建：nasm + ndisasm + rdoff 工具链 + 文档 + 冒烟验证。
#
# 全程只用 upstream 源码与发行版自带工具链，不下载任何预编译包：
#   仓库只带 configure.ac，先 autoreconf 生成 configure
#   构建后用官方 test 套件 + 一次真实 elf64 汇编/反汇编做验证
set -euo pipefail

NASM_REF="${NASM_REF:-nasm-3.02}"
REPO_URL="${REPO_URL:-https://github.com/netwide-assembler/nasm.git}"
WORK="${WORK:-${HOME}/nasm-build}"
REPOSITORY_ROOT="${REPOSITORY_ROOT:-$PWD}"
ARTIFACT_DIR="${REPOSITORY_ROOT}/_nasm_build/artifacts"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

echo "==== 构建参数 ===="
echo "NASM_REF   = ${NASM_REF}"
echo "WORK       = ${WORK}"
echo "ARTIFACTS  = ${ARTIFACT_DIR}"
echo "=================="

# ---------------------------------------------------------------- 1. 依赖
log "安装构建依赖"
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
  build-essential autoconf automake perl \
  asciidoc xmlto docbook-xsl xsltproc libxml2-utils texinfo groff-base \
  zip unzip xz-utils bzip2 >/dev/null
log "gcc: $(gcc -dumpversion) / perl: $(perl -e 'print $^V')"

# ---------------------------------------------------------------- 2. 源码
log "克隆 ${REPO_URL} (${NASM_REF})"
rm -rf "${WORK}"
mkdir -p "${WORK}"
git -c core.autocrlf=false clone --depth 1 --single-branch --branch "${NASM_REF}" \
  "${REPO_URL}" "${WORK}/src"
cd "${WORK}/src"
COMMIT="$(git rev-parse HEAD)"
log "commit ${COMMIT} ($(git log -1 --format=%cd --date=short))"

# ---------------------------------------------------------------- 3. 构建
log "生成 configure 脚本"
export PERL5LIB="$PWD${PERL5LIB:+:$PERL5LIB}"
if [ -x ./autogen.sh ]; then
  sh ./autogen.sh
else
  autoreconf -fiv
fi

log "configure"
./configure --prefix="${WORK}/install"

log "make -j$(nproc) all"
make -j"$(nproc)" all

# 手册：man 页只需要 asciidoc+xmlto，必做；HTML/txt/PDF 走 doc/Makefile，
# PDF 要 dblatex(TeX)，runner 上不值当，允许失败
log "构建 man 页"
MAN_OK=0
if make manpages >"${WORK}/man.log" 2>&1; then
  MAN_OK=1
  log "nasm.1 / ndisasm.1 生成成功"
else
  log "WARN: man 页生成失败，见 man.log"
  tail -8 "${WORK}/man.log" || true
fi

log "make doc（HTML/txt，PDF 需要 TeX，失败不致命）"
make doc >"${WORK}/doc.log" 2>&1 || log "WARN: 文档构建失败，见 doc.log"
tail -8 "${WORK}/doc.log" 2>/dev/null || true

# ---------------------------------------------------------------- 4. 验证
log "官方 test 套件 make test"
TEST_OK=0
if make test >"${WORK}/test.log" 2>&1; then
  TEST_OK=1
  log "make test 通过"
else
  log "WARN: make test 未通过，日志落在 test.log"
fi
tail -6 "${WORK}/test.log" 2>/dev/null || true

log "冒烟测试：elf64 汇编 + ndisasm 反汇编"
cat >"${WORK}/smoke.asm" <<'ASM'
        bits 64
        section .text
        global _start
_start:
        mov     rax, 60
        xor     rdi, rdi
        syscall
ASM
./nasm -f elf64 "${WORK}/smoke.asm" -o "${WORK}/smoke.o"
./ndisasm -b 64 -o 0x1000 "${WORK}/smoke.o" >"${WORK}/smoke.dis" 2>&1
grep -Eq 'mov (r|e)ax,0x3c' "${WORK}/smoke.dis" || {
  echo "FATAL: 反汇编结果不含预期指令" >&2
  cat "${WORK}/smoke.dis" >&2
  exit 1
}
log "smoke.o 生成正常（$(stat -c%s "${WORK}/smoke.o") 字节）"

# ---------------------------------------------------------------- 5. 收产物
log "收集产物"
rm -rf "${ARTIFACT_DIR}"
mkdir -p "${ARTIFACT_DIR}/bin" "${ARTIFACT_DIR}/man" "${ARTIFACT_DIR}/docs" "${ARTIFACT_DIR}/rdoff"

cp -f nasm ndisasm "${ARTIFACT_DIR}/bin/"
for t in rdoff/rdf2bin rdoff/rdf2com rdoff/rdf2ihx rdoff/rdf2ith rdoff/rdf2srec \
         rdoff/rdfdump rdoff/ldrdf rdoff/rdflib rdoff/rdx; do
  [ -f "$t" ] && cp -f "$t" "${ARTIFACT_DIR}/rdoff/"
done
[ -z "$(ls -A "${ARTIFACT_DIR}/rdoff" 2>/dev/null)" ] && rmdir "${ARTIFACT_DIR}/rdoff" 2>/dev/null || true
for m in nasm.1 ndisasm.1; do
  for cand in "$m" "doc/$m"; do
    [ -f "$cand" ] && { cp -f "$cand" "${ARTIFACT_DIR}/man/"; break; }
  done
done
for f in doc/nasmdoc.pdf doc/nasmdoc.txt doc/html/nasm00.html; do
  [ -f "$f" ] && cp -f "$f" "${ARTIFACT_DIR}/docs/"
done
cp -f doc/*.html "${ARTIFACT_DIR}/docs/" 2>/dev/null || true
cp -f CHANGES LICENSE README.md "${ARTIFACT_DIR}/" 2>/dev/null || true
cp -f "${WORK}/test.log" "${WORK}/doc.log" "${WORK}/man.log" "${WORK}/smoke.dis" "${ARTIFACT_DIR}/" 2>/dev/null || true

"${ARTIFACT_DIR}/bin/nasm" -v >"${ARTIFACT_DIR}/VERSION.txt"
{
  echo "ref=${NASM_REF}"
  echo "commit=${COMMIT}"
  echo "build_host=$(uname -s)-$(uname -m) glibc=$(ldd --version | head -1 | awk '{print $NF}')"
  echo "gcc=$(gcc --version | head -1)"
  echo "test_ok=${TEST_OK}"
  echo "manpages_ok=${MAN_OK}"
  echo "smoke=elf64 assemble + ndisasm disassemble ok"
} >>"${ARTIFACT_DIR}/VERSION.txt"

cd "${ARTIFACT_DIR}"
tar -czf "${REPOSITORY_ROOT}/_nasm_build/nasm-linux-x64.tar.gz" \
  bin rdoff man docs VERSION.txt CHANGES LICENSE README.md 2>/dev/null || true
zip -qr "${REPOSITORY_ROOT}/_nasm_build/nasm-linux-x64.zip" \
  bin rdoff man docs VERSION.txt CHANGES LICENSE README.md

if [ "${TEST_OK}" = "0" ]; then
  echo "FATAL: 官方 test 套件未通过" >&2
  exit 1
fi

log "产物清单："
find "${REPOSITORY_ROOT}/_nasm_build" -type f -printf '%10s  %p\n' | sort -k2 | head -40
