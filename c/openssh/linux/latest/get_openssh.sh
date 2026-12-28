#!/usr/bin/env bash
# OpenSSH 10.7p1（openssh/openssh-portable）Linux x86_64 构建脚本。
#
# 上游是 OpenBSD 的 portable OpenSSH，发布包由 cdn.openbsd.org 提供：
#   https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/openssh-10.7p1.tar.gz
# 官方 release notes 给出的 SHA256（base64）换算为十六进制即脚本中固定值。
# 构建脚本从官方源码包解压，启用 PAM，安装到稳定前缀 /opt/openssh，
# 生成本地测试密钥并启动临时 sshd 做真实的 ssh/scp 登录冒烟测试，
# 最后打包安装树与上游源码、日志和校验和。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='openssh'
VERSION="${OPENSSH_VERSION:-10.7p1}"
BASE_VERSION="${OPENSSH_BASE_VERSION:-10.7}"
INSTALL_PREFIX="/opt/openssh"
TARBALL_URL="${OPENSSH_TARBALL_URL:-https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/openssh-${VERSION}.tar.gz}"
TARBALL_SHA256="${OPENSSH_TARBALL_SHA256:-16f91007ae0b9730bafaa2d5f2ecf085e03e815d2c4283c325b4bfbb20d12460}"
WORK_DIR="${REPOSITORY_ROOT:-$TOP_DIR}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/openssh-${VERSION}"
TARBALL="$WORK_DIR/openssh-${VERSION}.tar.gz"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. host ===="
uname -a || true
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
gcc --version | sed -n '1p' || true
make --version | sed -n '1p' || true
openssl version || true
df -h / | sed -n '1,2p' || true

sudo rm -rf "$INSTALL_PREFIX"
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

echo "==== 1. fetch & verify upstream release tarball ===="
curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 -o "$TARBALL" "$TARBALL_URL" \
  || die "download failed: $TARBALL_URL"
ACTUAL_SHA256="$(sha256sum "$TARBALL" | awk '{print $1}')"
log "tarball=$(basename "$TARBALL") size=$(stat -c%s "$TARBALL") sha256=$ACTUAL_SHA256"
[ "$ACTUAL_SHA256" = "$TARBALL_SHA256" ] \
  || die "tarball sha256 mismatch: got $ACTUAL_SHA256 expected $TARBALL_SHA256"
tar -xzf "$TARBALL" -C "$WORK_DIR" || die "tarball extraction failed"
[ -f "$SRC_DIR/configure" ] || die "missing configure in extracted source: $SRC_DIR"
[ -f "$SRC_DIR/version.h" ] || die "missing version.h in extracted source"
SRC_VERSION_LINES="$(grep -E '^#define SSH_(VERSION|PORTABLE)' "$SRC_DIR/version.h" | tr '\n' ' ')"
log "PASS: checksum verified; upstream version.h: $SRC_VERSION_LINES"

echo "==== 2. install build dependencies ===="
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends \
  build-essential ca-certificates curl file pkg-config \
  zlib1g-dev libssl-dev libpam0g-dev \
  >"$LOG_DIR/apt_install.log" 2>&1 || { tail -n 80 "$LOG_DIR/apt_install.log"; die "apt install failed"; }
log "zlib=$(dpkg-query -W -f='${Version}' zlib1g-dev 2>/dev/null || echo '?')"
log "libssl-dev=$(dpkg-query -W -f='${Version}' libssl-dev 2>/dev/null || echo '?')"
log "libpam0g-dev=$(dpkg-query -W -f='${Version}' libpam0g-dev 2>/dev/null || echo '?')"

echo "==== 3. configure ===="
cd "$SRC_DIR"
set +e
./configure \
  --prefix="$INSTALL_PREFIX" \
  --sysconfdir="$INSTALL_PREFIX/etc/ssh" \
  --with-pam \
  --with-privsep-user=sshd \
  --with-privsep-path=/var/empty \
  >"$LOG_DIR/configure.log" 2>&1
rc=$?
set -e
tail -n 40 "$LOG_DIR/configure.log" | sed 's/^/  /'
[ "$rc" -eq 0 ] || { tail -n 120 "$LOG_DIR/configure.log"; die "configure failed (rc=$rc)"; }
log "PASS: configure completed"

echo "==== 4. build & install ===="
set +e
make -j"$(nproc)" >"$LOG_DIR/make.log" 2>&1
rc=$?
set -e
tail -n 20 "$LOG_DIR/make.log" | sed 's/^/  /'
[ "$rc" -eq 0 ] || { tail -n 120 "$LOG_DIR/make.log"; die "make failed (rc=$rc)"; }
log "PASS: make completed"

set +e
sudo make install >"$LOG_DIR/make_install.log" 2>&1
rc=$?
set -e
tail -n 20 "$LOG_DIR/make_install.log" | sed 's/^/  /'
[ "$rc" -eq 0 ] || { tail -n 120 "$LOG_DIR/make_install.log"; die "make install failed (rc=$rc)"; }
log "PASS: make install completed"

echo "==== 5. strip & verify installed tree ===="
: >"$LOG_DIR/strip.log"
while IFS= read -r bin; do
  if file "$bin" | grep -q 'ELF 64-bit.*x86-64'; then
    sudo strip --strip-unneeded "$bin" >>"$LOG_DIR/strip.log" 2>&1 || true
  fi
done < <(find "$INSTALL_PREFIX/bin" "$INSTALL_PREFIX/sbin" "$INSTALL_PREFIX/libexec" -type f -perm /111 2>/dev/null | LC_ALL=C sort)

EXPECTED_BINS=(
  bin/ssh
  bin/scp
  bin/sftp
  bin/ssh-add
  bin/ssh-agent
  bin/ssh-keygen
  bin/ssh-keyscan
  sbin/sshd
  libexec/sftp-server
  libexec/ssh-keysign
)
for rel in "${EXPECTED_BINS[@]}"; do
  [ -x "$INSTALL_PREFIX/$rel" ] || die "missing installed executable: $rel"
done
find "$INSTALL_PREFIX" -type f | LC_ALL=C sort >"$LOG_DIR/installed_files.txt"
log "installed executables:"
for rel in "${EXPECTED_BINS[@]}"; do
  file "$INSTALL_PREFIX/$rel" | sed 's/^/  /'
done
ldd "$INSTALL_PREFIX/bin/ssh" >"$LOG_DIR/ldd_ssh.log" 2>&1 || true
ldd "$INSTALL_PREFIX/sbin/sshd" >"$LOG_DIR/ldd_sshd.log" 2>&1 || true
log "PASS: installed binary tree verified"

echo "==== 6. version / keygen smoke ===="
SSH_VERSION_OUT="$("$INSTALL_PREFIX/bin/ssh" -V 2>&1)"
printf '%s\n' "$SSH_VERSION_OUT" >"$LOG_DIR/ssh_version.log"
printf '%s\n' "$SSH_VERSION_OUT" | sed 's/^/  /'
printf '%s\n' "$SSH_VERSION_OUT" | grep -Eq '^OpenSSH_10\.7(p[0-9]+)?' \
  || die "unexpected ssh -V output: $SSH_VERSION_OUT"
RUNTIME_VERSION="${SSH_VERSION_OUT%%,*}"
log "runtime_version=$RUNTIME_VERSION"

set +e
SSHD_VERSION_OUT="$("$INSTALL_PREFIX/sbin/sshd" -V 2>&1)"
sshd_rc=$?
set -e
printf 'rc=%s\n%s\n' "$sshd_rc" "$SSHD_VERSION_OUT" >"$LOG_DIR/sshd_version.log"
sed 's/^/  /' "$LOG_DIR/sshd_version.log"
if [ "$sshd_rc" -eq 0 ] && [ -n "$SSHD_VERSION_OUT" ]; then
  printf '%s\n' "$SSHD_VERSION_OUT" | grep -Eq 'OpenSSH_10\.7' \
    || die "unexpected sshd -V output: $SSHD_VERSION_OUT"
fi

TEST_DIR="$WORK_DIR/smoke"
mkdir -p "$TEST_DIR"
chmod 700 "$TEST_DIR"
"$INSTALL_PREFIX/bin/ssh-keygen" -t ed25519 -N '' \
  -f "$TEST_DIR/host_ed25519" -C openssh-smoke-host >"$LOG_DIR/keygen_host.log" 2>&1
"$INSTALL_PREFIX/bin/ssh-keygen" -t ed25519 -N '' \
  -f "$TEST_DIR/client_ed25519" -C openssh-smoke-client >"$LOG_DIR/keygen_client.log" 2>&1
if ! id -u sshtest >/dev/null 2>&1; then
  sudo useradd --create-home --shell /bin/bash sshtest >>"$LOG_DIR/useradd.log" 2>&1
fi
# Ubuntu runner 的 runner 账号密码字段是 "!"（锁定），新版 OpenSSH 会直接拒绝
# 锁定账号的公钥登录；这里用专门创建的 sshtest 账号并设置普通密码哈希解锁。
printf 'sshtest:openssh-smoke-password\n' | sudo chpasswd >>"$LOG_DIR/useradd.log" 2>&1
sudo passwd -S sshtest >>"$LOG_DIR/useradd.log" 2>&1 || true
sudo install -d -m 0700 -o sshtest -g sshtest /home/sshtest/.ssh
sudo install -m 0600 -o sshtest -g sshtest "$TEST_DIR/client_ed25519.pub" /home/sshtest/.ssh/authorized_keys
chmod 600 "$TEST_DIR/authorized_keys" 2>/dev/null || true
"$INSTALL_PREFIX/bin/ssh-keygen" -lf "$TEST_DIR/client_ed25519.pub" \
  >"$LOG_DIR/keygen_fingerprint.log" 2>&1
cat "$LOG_DIR/keygen_fingerprint.log" | sed 's/^/  /'
grep -q 'ED25519' "$LOG_DIR/keygen_fingerprint.log" || die "keygen fingerprint smoke failed"
log "PASS: keygen ed25519 + fingerprint verified"

echo "==== 7. functional sshd + ssh + scp smoke ===="
sudo mkdir -p /var/empty
sudo chown root:root /var/empty
sudo chmod 0755 /var/empty
if ! id -u sshd >/dev/null 2>&1; then
  if ! sudo useradd --system --no-create-home --shell /usr/sbin/nologin sshd >"$LOG_DIR/useradd.log" 2>&1; then
    sudo groupadd --system sshd >>"$LOG_DIR/useradd.log" 2>&1 || true
    sudo useradd --system --gid sshd --no-create-home --shell /usr/sbin/nologin sshd >>"$LOG_DIR/useradd.log" 2>&1
  fi
fi
id sshd >"$LOG_DIR/privsep_user.log"
cat "$LOG_DIR/privsep_user.log" | sed 's/^/  /'

PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
PID_FILE="$TEST_DIR/sshd.pid"
SSHD_SMOKE_LOG="$LOG_DIR/sshd_smoke.log"
cat >"$TEST_DIR/sshd_config" <<EOF
Port $PORT
ListenAddress 127.0.0.1
AddressFamily inet
HostKey $TEST_DIR/host_ed25519
PidFile $PID_FILE
AuthorizedKeysFile .ssh/authorized_keys
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
PermitRootLogin no
StrictModes no
UseDNS no
LogLevel VERBOSE
Subsystem sftp $INSTALL_PREFIX/libexec/sftp-server
EOF

cleanup_sshd() {
  if sudo test -f "$PID_FILE"; then
    sudo kill "$(sudo cat "$PID_FILE")" 2>/dev/null || true
  fi
}
trap cleanup_sshd EXIT

if ! sudo "$INSTALL_PREFIX/sbin/sshd" -f "$TEST_DIR/sshd_config" -E "$SSHD_SMOKE_LOG"; then
  sudo cat "$SSHD_SMOKE_LOG" 2>/dev/null || true
  die "sshd failed to start"
fi
started=0
for _ in $(seq 1 50); do
  if python3 - "$PORT" <<'PY'
import socket, sys
s = socket.socket()
s.settimeout(0.2)
try:
    sys.exit(0 if s.connect_ex(("127.0.0.1", int(sys.argv[1]))) == 0 else 1)
finally:
    s.close()
PY
  then
    started=1
    break
  fi
  sleep 0.2
done
[ "$started" -eq 1 ] || { sudo cat "$SSHD_SMOKE_LOG" 2>/dev/null || true; die "sshd did not listen on 127.0.0.1:$PORT"; }
log "sshd listening on 127.0.0.1:$PORT (uid=$(id -un))"

USER_NAME="sshtest"
SSH_COMMON=(
  -p "$PORT"
  -i "$TEST_DIR/client_ed25519"
  -o BatchMode=yes
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o GlobalKnownHostsFile=/dev/null
  -o IdentitiesOnly=yes
  -o PreferredAuthentications=publickey
  -o PasswordAuthentication=no
  -o ConnectTimeout=10
)
set +e
SSH_OUT="$("$INSTALL_PREFIX/bin/ssh" "${SSH_COMMON[@]}" "${USER_NAME}@127.0.0.1" 'printf openssh-smoke-ok' 2>"$LOG_DIR/ssh_client_smoke.log")"
ssh_rc=$?
set -e
printf 'rc=%s stdout=%s\n' "$ssh_rc" "$SSH_OUT" >>"$LOG_DIR/ssh_client_smoke.log"
cat "$LOG_DIR/ssh_client_smoke.log" | sed 's/^/  /'
if [ "$ssh_rc" -ne 0 ]; then
  sudo cat "$SSHD_SMOKE_LOG" 2>/dev/null || true
  ls -ld "$TEST_DIR" "$TEST_DIR/authorized_keys" "$TEST_DIR/client_ed25519" "$TEST_DIR/host_ed25519" || true
  namei -l "$TEST_DIR/authorized_keys" || true
  die "ssh smoke failed (rc=$ssh_rc)"
fi
[ "$SSH_OUT" = "openssh-smoke-ok" ] || die "unexpected ssh stdout: $SSH_OUT"

echo 'openssh-scp-smoke-ok' >"$TEST_DIR/payload.txt"
SCP_COMMON=(
  -P "$PORT"
  -i "$TEST_DIR/client_ed25519"
  -o BatchMode=yes
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o GlobalKnownHostsFile=/dev/null
  -o IdentitiesOnly=yes
  -o PreferredAuthentications=publickey
  -o PasswordAuthentication=no
  -o ConnectTimeout=10
)
set +e
"$INSTALL_PREFIX/bin/scp" "${SCP_COMMON[@]}" \
  "$TEST_DIR/payload.txt" "${USER_NAME}@127.0.0.1:/home/sshtest/received.txt" \
  >"$LOG_DIR/scp_smoke.log" 2>&1
scp_rc=$?
set -e
cat "$LOG_DIR/scp_smoke.log" | sed 's/^/  /'
[ "$scp_rc" -eq 0 ] || die "scp smoke failed (rc=$scp_rc)"
sudo grep -qx 'openssh-scp-smoke-ok' /home/sshtest/received.txt || die "scp payload mismatch"
sudo grep -q 'Accepted publickey' "$SSHD_SMOKE_LOG" || { sudo cat "$SSHD_SMOKE_LOG"; die "sshd log missing Accepted publickey"; }
log "PASS: ssh command + scp transfer over local sshd succeeded"
cleanup_sshd
trap - EXIT
sudo chown "$(id -u):$(id -g)" "$SSHD_SMOKE_LOG" 2>/dev/null || true

echo "==== 8. collect artifacts ===="
mkdir -p "$ART_DIR/bin" "$ART_DIR/sbin"
cp -a "$INSTALL_PREFIX"/bin/. "$ART_DIR/bin/"
cp -a "$INSTALL_PREFIX"/sbin/. "$ART_DIR/sbin/"
sudo tar -czf "$ART_DIR/openssh-${VERSION}-linux-x64.tar.gz" -C / opt/openssh
sudo chown "$(id -u):$(id -g)" "$ART_DIR/openssh-${VERSION}-linux-x64.tar.gz"
cp "$TARBALL" "$ART_DIR/openssh-${VERSION}-upstream.tar.gz"

cp "$LOG_DIR/configure.log" "$LOG_DIR/make.log" "$LOG_DIR/make_install.log" \
   "$LOG_DIR/ssh_version.log" "$LOG_DIR/sshd_version.log" \
   "$LOG_DIR/keygen_fingerprint.log" "$LOG_DIR/sshd_smoke.log" \
   "$LOG_DIR/ssh_client_smoke.log" "$LOG_DIR/scp_smoke.log" \
   "$LOG_DIR/installed_files.txt" "$LOG_DIR/ldd_ssh.log" "$LOG_DIR/ldd_sshd.log" \
   "$LOG_DIR/privsep_user.log" "$LOG_DIR/strip.log" "$LOG_DIR/apt_install.log" \
   "$ART_DIR/"

cat >"$ART_DIR/build-info.txt" <<EOF
project=openssh/openssh-portable
version=${VERSION}
base_version=${BASE_VERSION}
runtime_version=${RUNTIME_VERSION}
source_url=${TARBALL_URL}
source_sha256=${TARBALL_SHA256}
upstream_tarball=openssh-${VERSION}-upstream.tar.gz
install_prefix=${INSTALL_PREFIX}
os=linux
arch=$(uname -m)
runner_os=$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"')
cc=$(gcc --version | sed -n '1p')
openssl=$(openssl version)
zlib_dev=$(dpkg-query -W -f='\${Version}' zlib1g-dev 2>/dev/null || echo '?')
libssl_dev=$(dpkg-query -W -f='\${Version}' libssl-dev 2>/dev/null || echo '?')
libpam_dev=$(dpkg-query -W -f='\${Version}' libpam0g-dev 2>/dev/null || echo '?')
configure_flags=--prefix=${INSTALL_PREFIX} --sysconfdir=${INSTALL_PREFIX}/etc/ssh --with-pam --with-privsep-user=sshd --with-privsep-path=/var/empty
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
cp "$ART_DIR/build-info.txt" "$ART_DIR/VERSION.txt"

(
  cd "$ART_DIR"
  find . -type f ! -name 'sha256sums.txt' -print0 \
    | LC_ALL=C sort -z | xargs -0 sha256sum > sha256sums.txt
  sha256sum -c sha256sums.txt >"$LOG_DIR/sha256_check.log"
)
tail -n 10 "$LOG_DIR/sha256_check.log" | sed 's/^/  /'
log "artifact count=$(find "$ART_DIR" -type f | wc -l | tr -d ' ')"
ls -lh "$ART_DIR" "$ART_DIR/bin" "$ART_DIR/sbin" | sed 's/^/  /'
echo "==== 9. done ===="
