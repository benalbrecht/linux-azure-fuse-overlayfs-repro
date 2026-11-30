#!/usr/bin/env bash
# Minimal zero-network rootless Podman reproducer for mkdirat() returning EINVAL
# on fuse-overlayfs mounts with --uidmap 0:65537:65536.
#
# Requires: podman, fuse-overlayfs, newuidmap, newgidmap, tar
# Optional: strace
set -euo pipefail

LOG_DIR="${REPRO_LOG_DIR:-$(pwd)/logs/podman}"
WORK_BASE="${REPRO_BASE_DIR:-/tmp}"
mkdir -p "$LOG_DIR"

for cmd in podman fuse-overlayfs newuidmap newgidmap tar ldd; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: missing required command: $cmd" >&2
    exit 2
  fi
done

HAVE_STRACE=0
if command -v strace >/dev/null 2>&1; then
  HAVE_STRACE=1
fi

lookup_subid() {
  local file="$1"
  local user_name user_id
  user_name="$(id -un)"
  user_id="$(id -u)"
  awk -F: -v u="$user_name" -v uid="$user_id" '
    ($1 == u || $1 == uid) && $3 > max { start = $2; max = $3 }
    END { if (max > 0) printf "%s %s\n", start, max }
  ' "$file"
}

read -r SUBUID_START SUBUID_COUNT < <(lookup_subid /etc/subuid || true)
read -r SUBGID_START SUBGID_COUNT < <(lookup_subid /etc/subgid || true)

if [[ -z "${SUBUID_START:-}" || -z "${SUBGID_START:-}" ]]; then
  echo "ERROR: no /etc/subuid or /etc/subgid entries for $(id -un)" >&2
  exit 2
fi

FUSE_VER="$(fuse-overlayfs --version 2>&1 | grep -m1 '^fuse-overlayfs' || fuse-overlayfs --version 2>&1 | head -n1)"
echo "Kernel: $(uname -r) | $(podman --version) | ${FUSE_VER}"
echo "SubUID range: ${SUBUID_START} (${SUBUID_COUNT} IDs) | SubGID range: ${SUBGID_START} (${SUBGID_COUNT} IDs)"
echo "Logs: ${LOG_DIR}"
echo

WORKDIR="$(mktemp -d "${WORK_BASE%/}/repro-podman.XXXXXX")"
mkdir -p "${WORKDIR}"/{graphroot,runroot,rootfs/bin}

PODMAN_FLAGS=(
  --root "${WORKDIR}/graphroot"
  --runroot "${WORKDIR}/runroot"
  --cgroup-manager=cgroupfs
  --storage-driver=overlay
  --storage-opt=overlay.mount_program=/usr/bin/fuse-overlayfs
)

cleanup() {
  XDG_RUNTIME_DIR="${WORKDIR}/runroot" podman "${PODMAN_FLAGS[@]}" system reset -f >/dev/null 2>&1 || true
  rm -rf "$WORKDIR" 2>/dev/null || true
}
trap cleanup EXIT

# Build a minimal local image containing only /bin/true and its shared libs (no registry needed).
cp /bin/true "${WORKDIR}/rootfs/bin/true"
while IFS= read -r lib; do
  [[ -n "$lib" && -e "$lib" ]] || continue
  mkdir -p "${WORKDIR}/rootfs$(dirname "$lib")"
  cp -L "$lib" "${WORKDIR}/rootfs${lib}"
done < <(ldd /bin/true | awk '{for (i = 1; i <= NF; i++) if ($i ~ /^\//) print $i}')

tar -C "${WORKDIR}/rootfs" -cf "${WORKDIR}/true.tar" .
XDG_RUNTIME_DIR="${WORKDIR}/runroot" podman "${PODMAN_FLAGS[@]}" import "${WORKDIR}/true.tar" localhost/repro-true:latest >/dev/null 2>&1

run_case() {
  local name="$1"
  local min_ids="$2"
  shift 2

  if (( SUBUID_COUNT < min_ids || SUBGID_COUNT < min_ids )); then
    printf "%-18s SKIP (need >= %d subuids/subgids, have %d/%d)\n" \
      "$name" "$min_ids" "$SUBUID_COUNT" "$SUBGID_COUNT"
    return 0
  fi

  local out_log="${LOG_DIR}/${name}.output.log"
  local strace_log="${LOG_DIR}/${name}.strace.log"
  local rc=0

  if (( HAVE_STRACE == 1 )); then
    XDG_RUNTIME_DIR="${WORKDIR}/runroot" \
      strace -f -s 256 \
      -e trace=mkdir,mkdirat,chown,fchown,fchownat,lchown,mount,mount_setattr,open_tree,setxattr \
      -o "$strace_log" \
      podman "${PODMAN_FLAGS[@]}" run --rm --network=none "$@" localhost/repro-true:latest /bin/true \
      >"$out_log" 2>&1 || rc=$?
  else
    XDG_RUNTIME_DIR="${WORKDIR}/runroot" \
      podman "${PODMAN_FLAGS[@]}" run --rm --network=none "$@" localhost/repro-true:latest /bin/true \
      >"$out_log" 2>&1 || rc=$?
  fi

  if (( rc == 0 )); then
    printf "%-18s PASS\n" "$name"
  else
    printf "%-18s FAIL (exit %d)\n" "$name" "$rc"
    sed 's/^/  | /' "$out_log"
    if [[ -r "$strace_log" ]]; then
      echo "  --- strace excerpt around EINVAL ---"
      grep -n -C 5 'EINVAL' "$strace_log" | head -n 30 | sed 's/^/  | /' || true
    fi
  fi
  return "$rc"
}

OVERALL=0
run_case "no-uidmap"    1      || OVERALL=1
run_case "uidmap-1000"  2000   --uidmap 0:1000:1000   --gidmap 0:1000:1000   || OVERALL=1
run_case "uidmap-65537" 131073 --uidmap 0:65537:65536 --gidmap 0:65537:65536 || OVERALL=1

exit "$OVERALL"
