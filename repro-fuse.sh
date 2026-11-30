#!/usr/bin/env bash
# Minimal standalone reproducer (no Podman) for mkdirat() returning EINVAL on
# a user-namespace fuse-overlayfs mount with uidmapping/gidmapping.
#
# Requires: unshare, newuidmap, newgidmap, fuse-overlayfs, fusermount3, python3
# Optional: strace (recommended to prove FUSE userspace receives no request)
set -euo pipefail

LOG_DIR="${REPRO_LOG_DIR:-$(pwd)/logs/fuse}"
WORK_BASE="${REPRO_BASE_DIR:-/tmp}"
mkdir -p "$LOG_DIR"

for cmd in unshare newuidmap newgidmap fuse-overlayfs fusermount3 python3; do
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
echo "Kernel: $(uname -r) | ${FUSE_VER}"
echo "SubUID range: ${SUBUID_START} (${SUBUID_COUNT} IDs) | SubGID range: ${SUBGID_START} (${SUBGID_COUNT} IDs)"
echo "Logs: ${LOG_DIR}"
echo

run_case() {
  local name="$1"
  local uidmap="$2"
  local target_uid="$3"
  local min_ids="$4"

  if (( SUBUID_COUNT < min_ids || SUBGID_COUNT < min_ids )); then
    printf "%-18s SKIP (need >= %d subuids/subgids, have %d/%d)\n" \
      "$name" "$min_ids" "$SUBUID_COUNT" "$SUBGID_COUNT"
    return 0
  fi

  local workdir fuse_log strace_log out_log
  workdir="$(mktemp -d "${WORK_BASE%/}/repro-fuse-${name}.XXXXXX")"
  fuse_log="${LOG_DIR}/${name}.fuse-debug.log"
  strace_log="${LOG_DIR}/${name}.strace.log"
  out_log="${LOG_DIR}/${name}.output.log"
  mkdir -p "${workdir}"/{lower,upper,work,merged}

  # Inner script runs inside the unprivileged user+mount namespace.
  cat > "${workdir}/inner.sh" <<'INNER'
#!/usr/bin/env bash
set -euo pipefail

WORKDIR="$1"
UIDMAP="$2"
TARGET_UID="$3"
FUSE_LOG="$4"
STRACE_LOG="$5"
HAVE_STRACE="$6"

OPTS="lowerdir=${WORKDIR}/lower,upperdir=${WORKDIR}/upper,workdir=${WORKDIR}/work,volatile"
if [[ -n "$UIDMAP" ]]; then
  OPTS="${OPTS},uidmapping=${UIDMAP},gidmapping=${UIDMAP}"
fi

# Inner helper that starts fuse-overlayfs -d, exercises chown + mkdirat, and cleans up.
run_body() {
  FUSE_PID=""
  cleanup() {
    fusermount3 -u "${WORKDIR}/merged" 2>/dev/null || umount "${WORKDIR}/merged" 2>/dev/null || true
    if [[ -n "${FUSE_PID:-}" ]]; then
      wait "$FUSE_PID" 2>/dev/null || true
    fi
    rm -rf "${WORKDIR}/upper" "${WORKDIR}/work" "${WORKDIR}/lower" "${WORKDIR}/merged" 2>/dev/null || true
  }
  trap cleanup EXIT

  if (( TARGET_UID >= 0 )); then
    chown "${TARGET_UID}:${TARGET_UID}" "${WORKDIR}/upper"
  fi

  fuse-overlayfs -d -o "$OPTS" "${WORKDIR}/merged" >"$FUSE_LOG" 2>&1 &
  FUSE_PID=$!

  local mounted=0
  for _ in $(seq 1 50); do
    if mountpoint -q "${WORKDIR}/merged"; then
      mounted=1
      break
    fi
    if ! kill -0 "$FUSE_PID" 2>/dev/null; then
      break
    fi
    sleep 0.1
  done
  if (( mounted == 0 )); then
    echo "FAIL: fuse-overlayfs did not mount (see ${FUSE_LOG})"
    return 1
  fi

  python3 - "${WORKDIR}/merged" "$TARGET_UID" <<'PY'
import errno, os, sys

merged = sys.argv[1]
target_uid = int(sys.argv[2])
failed = False

if target_uid >= 0:
    os.chown(merged, target_uid, target_uid)
    st = os.stat(merged)
    print(f"fchownat/chown({target_uid}:{target_uid}): OK (stat uid={st.st_uid} gid={st.st_gid})")

def try_mkdir(label, fn):
    global failed
    try:
        fn()
        print(f"{label}: OK")
    except OSError as e:
        failed = True
        name = errno.errorcode.get(e.errno, str(e.errno))
        print(f"{label}: FAIL ({name}: {e.strerror})")

# 1. Exact Podman pattern: openat(O_RDONLY|O_PATH) + mkdirat(fd, "etc", 0755)
def case_opath():
    fd = os.open(merged, os.O_RDONLY | os.O_PATH)
    try:
        os.mkdir("etc", 0o755, dir_fd=fd)
    finally:
        os.close(fd)

# 2. Regular O_DIRECTORY dirfd: openat(O_RDONLY|O_DIRECTORY) + mkdirat(fd, "etc-dirfd", 0755)
def case_odir():
    fd = os.open(merged, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.mkdir("etc-dirfd", 0o755, dir_fd=fd)
    finally:
        os.close(fd)

# 3. Direct path mkdir: mkdirat(AT_FDCWD, ".../etc-path", 0755)
def case_path():
    os.mkdir(os.path.join(merged, "etc-path"), 0o755)

try_mkdir("mkdirat(O_PATH fd, 'etc')", case_opath)
try_mkdir("mkdirat(O_DIRECTORY fd, 'etc-dirfd')", case_odir)
try_mkdir("mkdir('.../etc-path')", case_path)

sys.exit(1 if failed else 0)
PY
}

export -f run_body
export WORKDIR OPTS TARGET_UID FUSE_LOG

if (( HAVE_STRACE == 1 )); then
  strace -f -s 256 \
    -e trace=mkdir,mkdirat,chown,fchown,fchownat,lchown,mount,mount_setattr,open_tree,setxattr \
    -o "$STRACE_LOG" \
    bash -c 'set -euo pipefail; run_body'
else
  run_body
fi
INNER
  chmod +x "${workdir}/inner.sh"

  local rc=0
  python3 - \
    "${workdir}/inner.sh" "$workdir" "$uidmap" "$target_uid" \
    "$fuse_log" "$strace_log" "$HAVE_STRACE" \
    "$SUBUID_START" "$SUBUID_COUNT" "$SUBGID_START" "$SUBGID_COUNT" \
    >"$out_log" 2>&1 <<'LAUNCHER' || rc=$?
import os, subprocess, sys

(
    inner_sh, workdir, uidmap, target_uid,
    fuse_log, strace_log, have_strace,
    subuid_start, subuid_count, subgid_start, subgid_count,
) = sys.argv[1:]

# Use pipes instead of FIFOs so a child failure (e.g. EPERM from AppArmor) returns EOF immediately.
ready_r, ready_w = os.pipe()
go_r, go_w = os.pipe()
os.set_inheritable(ready_w, True)
os.set_inheritable(go_r, True)

child_cmd = [
    "unshare", "--user", "--mount",
    "bash", "-c",
    f'echo $$ >&{ready_w}; exec {ready_w}>&-; read -r _ <&{go_r}; exec {go_r}<&-; exec "$@"',
    "_",
    inner_sh, workdir, uidmap, target_uid, fuse_log, strace_log, have_strace,
]

proc = subprocess.Popen(child_cmd, pass_fds=(ready_w, go_r))
os.close(ready_w)
os.close(go_r)

try:
    with os.fdopen(ready_r, "r") as rf:
        ns_pid = rf.readline().strip()
    if not ns_pid:
        os.close(go_w)
        sys.exit(proc.wait() or 1)

    uid = str(os.getuid())
    gid = str(os.getgid())
    subprocess.run(
        ["newuidmap", ns_pid, "0", uid, "1", "1", subuid_start, subuid_count],
        check=True,
    )
    subprocess.run(
        ["newgidmap", ns_pid, "0", gid, "1", "1", subgid_start, subgid_count],
        check=True,
    )
    os.write(go_w, b"go\n")
    os.close(go_w)
    sys.exit(proc.wait())
except Exception:
    try:
        os.close(go_w)
    except OSError:
        pass
    proc.terminate()
    proc.wait()
    raise
LAUNCHER
  rm -rf "$workdir"

  local fuse_mkdir_count
  fuse_mkdir_count="$(grep -c 'opcode: MKDIR' "$fuse_log" 2>/dev/null || true)"

  if (( rc == 0 )); then
    printf "%-18s PASS (FUSE MKDIR opcodes received: %s)\n" "$name" "$fuse_mkdir_count"
  else
    printf "%-18s FAIL (FUSE MKDIR opcodes received: %s)\n" "$name" "$fuse_mkdir_count"
    sed 's/^/  | /' "$out_log"
    if [[ -r "$strace_log" ]]; then
      echo "  --- strace excerpt (EINVAL / fchown / mkdir) ---"
      grep -E 'EINVAL|fchown|chown|mkdir' "$strace_log" | tail -n 20 | sed 's/^/  | /' || true
    fi
  fi
  return "$rc"
}

OVERALL=0
run_case "no-uidmap"    ""              -1    1      || OVERALL=1
run_case "uidmap-1000"  "0:1000:1000"   1000  2000   || OVERALL=1
run_case "uidmap-65537" "0:65537:65536" 65537 131073 || OVERALL=1

exit "$OVERALL"
