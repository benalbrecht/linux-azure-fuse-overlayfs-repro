#!/usr/bin/env bash
set -euo pipefail

WORK_BASE="${REPRO_BASE_DIR:-/tmp}"

echo "=== System ==="
uname -a
if [[ -r /proc/version_signature ]]; then
  echo "version_signature: $(cat /proc/version_signature)"
fi
if [[ -r /etc/os-release ]]; then
  grep -E '^(NAME|VERSION|VERSION_ID|VERSION_CODENAME)=' /etc/os-release || true
fi

echo
echo "=== Packages ==="
if command -v dpkg-query >/dev/null 2>&1; then
  dpkg-query -W -f='${Package}\t${Version}\n' \
    fuse-overlayfs libfuse3-4 libfuse3-3 uidmap podman crun strace \
    "linux-image-$(uname -r)" 2>/dev/null || true
fi
if command -v fuse-overlayfs >/dev/null 2>&1; then
  fuse-overlayfs --version || true
fi
if command -v podman >/dev/null 2>&1; then
  podman --version || true
fi
if command -v crun >/dev/null 2>&1; then
  crun --version | head -n 3 || true
fi

echo
echo "=== Security / Sysctl ==="
if [[ -r /sys/kernel/security/lsm ]]; then
  echo "lsm: $(cat /sys/kernel/security/lsm)"
fi
for key in \
  kernel.apparmor_restrict_unprivileged_userns \
  kernel.apparmor_restrict_unprivileged_unconfined \
  kernel.unprivileged_userns_clone \
  user.max_user_namespaces \
  kernel.overflowuid \
  kernel.overflowgid \
  fs.protected_regular \
  fs.protected_fifos; do
  proc_path="/proc/sys/${key//./\/}"
  if [[ -r "$proc_path" ]]; then
    val="$(cat "$proc_path")"
  else
    val="<unavailable>"
  fi
  echo "$key = $val"
done

echo
echo "=== Kernel Config (FUSE / USER_NS / OVERLAY / APPARMOR) ==="
CFG="/boot/config-$(uname -r)"
if [[ -r "$CFG" ]]; then
  grep -E '^(# )?CONFIG_(FUSE|CUSE|VIRTIO_FS|USER_NS|OVERLAY_FS|SECURITY_APPARMOR)' "$CFG" || true
elif [[ -r /proc/config.gz ]]; then
  zgrep -E '^(# )?CONFIG_(FUSE|CUSE|VIRTIO_FS|USER_NS|OVERLAY_FS|SECURITY_APPARMOR)' /proc/config.gz || true
else
  echo "(kernel config not readable)"
fi

echo
echo "=== User / SubIDs / Filesystem ==="
id
echo "subuid:"
grep -E "^($(id -un)|$(id -u)):" /etc/subuid 2>/dev/null || echo "  (none)"
echo "subgid:"
grep -E "^($(id -un)|$(id -u)):" /etc/subgid 2>/dev/null || echo "  (none)"
echo "work base ($WORK_BASE):"
df -T "$WORK_BASE" || true
findmnt -T "$WORK_BASE" || true
