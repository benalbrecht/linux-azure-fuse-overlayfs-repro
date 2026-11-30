#!/usr/bin/env bash
# Narrow down why sublet-runtime + fuse-overlayfs fails with mkdir EINVAL while runner passes.
set -euo pipefail

LOG_DIR="${REPRO_LOG_DIR:-$(pwd)/logs/bisect}"
mkdir -p "$LOG_DIR"

STAGE="$(mktemp -d /tmp/repro-stage.XXXXXX)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "${STAGE}/rootfs/bin"
cp /bin/true "${STAGE}/rootfs/bin/true"
while IFS= read -r lib; do
  [[ -n "$lib" && -e "$lib" ]] || continue
  mkdir -p "${STAGE}/rootfs$(dirname "$lib")"
  cp -L "$lib" "${STAGE}/rootfs${lib}"
done < <(ldd /bin/true | awk '{for (i = 1; i <= NF; i++) if ($i ~ /^\//) print $i}')
cat > "${STAGE}/Containerfile" <<'EOF'
FROM scratch
COPY rootfs/ /
EOF
chmod -R a+rX "$STAGE"

if ! id -u sublet-runtime >/dev/null 2>&1; then
  sudo useradd -m -s /usr/sbin/nologin -K SUB_UID_COUNT=262144 -K SUB_GID_COUNT=262144 sublet-runtime
fi
sudo loginctl enable-linger sublet-runtime
SR_UID="$(id -u sublet-runtime)"
RUNNER_UID="$(id -u)"

echo "=== Diagnostics ==="
echo "runner: $(id) | home=$(ls -ld "$HOME")"
echo "sublet-runtime: $(id sublet-runtime) | home=$(sudo ls -ld /home/sublet-runtime)"
echo "dev/fuse: $(ls -l /dev/fuse)"
if command -v getfacl >/dev/null 2>&1; then
  echo "--- getfacl /home /home/sublet-runtime ---"
  sudo getfacl -p /home /home/sublet-runtime || true
fi
echo

run_as_user() {
  local name="$1"
  local target_user="$2"
  local target_uid="$3"
  local use_env_i="$4"  # yes | no
  local use_tmp="$5"    # yes | no

  local out_log="${LOG_DIR}/${name}.log"
  local rc=0
  local target_home
  target_home="$(getent passwd "$target_user" | cut -d: -f6)"

  local -a env_cmd=()
  if [[ "$use_env_i" == "yes" ]]; then
    env_cmd=(env -i HOME="$target_home" USER="$target_user" LOGNAME="$target_user" PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin XDG_RUNTIME_DIR="/run/user/${target_uid}" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${target_uid}/bus")
  else
    env_cmd=(env HOME="$target_home" XDG_RUNTIME_DIR="/run/user/${target_uid}" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${target_uid}/bus")
  fi

  (cd /tmp && sudo -H -u "$target_user" "${env_cmd[@]}" bash -c '
    set -euo pipefail
    mkdir -p "$HOME/.config/containers"
    printf "[storage]\ndriver = \"overlay\"\n[storage.options.overlay]\nmount_program = \"/usr/bin/fuse-overlayfs\"\n" > "$HOME/.config/containers/storage.conf"
    if [[ "$2" == "yes" ]]; then
      wd="$(mktemp -d /tmp/bisect-u.XXXXXX)"
      trap "rm -rf $wd" EXIT
      pflags=(--root "$wd/graph" --runroot "$wd/run" --cgroup-manager=cgroupfs)
    else
      pflags=()
      podman system reset -f >/dev/null 2>&1 || true
    fi
    podman "${pflags[@]}" build -t "localhost/t:latest" -f "$1/Containerfile" "$1"
    podman "${pflags[@]}" run --rm --network=none --uidmap 0:65537:65536 --gidmap 0:65537:65536 localhost/t:latest /bin/true
  ' _ "$STAGE" "$use_tmp") >"$out_log" 2>&1 || rc=$?

  if (( rc == 0 )); then
    printf "%-28s PASS\n" "$name"
  else
    printf "%-28s FAIL (exit %d)\n" "$name" "$rc"
    tail -n 10 "$out_log" | sed 's/^/  | /'
  fi
  return "$rc"
}

OVERALL=0
run_as_user "C-sr-before-setfacl"  sublet-runtime  "$SR_UID"     yes no  || OVERALL=1

echo
echo "=== Stripping POSIX ACLs from /home/sublet-runtime ==="
sudo setfacl -b -R /home/sublet-runtime
sudo ls -ld /home/sublet-runtime

run_as_user "F-sr-after-setfacl"   sublet-runtime  "$SR_UID"     yes no  || OVERALL=1

exit "$OVERALL"
