#!/usr/bin/env bash
# Systematic bisect of differences between repro-podman.sh (PASS) and sublet CI (FAIL).
set -euo pipefail

LOG_DIR="${REPRO_LOG_DIR:-$(pwd)/logs/bisect}"
mkdir -p "$LOG_DIR"

echo "Kernel: $(uname -r) | $(podman --version)"
echo "Filesystem mounts for /tmp, /home, /run:"
df -T /tmp /home /run || true
echo

# Build a static-ish /bin/true + libs directory for both import and podman build
STAGE="$(mktemp -d /tmp/repro-stage.XXXXXX)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "${STAGE}/rootfs/bin"
cp /bin/true "${STAGE}/rootfs/bin/true"
while IFS= read -r lib; do
  [[ -n "$lib" && -e "$lib" ]] || continue
  mkdir -p "${STAGE}/rootfs$(dirname "$lib")"
  cp -L "$lib" "${STAGE}/rootfs${lib}"
done < <(ldd /bin/true | awk '{for (i = 1; i <= NF; i++) if ($i ~ /^\//) print $i}')
tar -C "${STAGE}/rootfs" -cf "${STAGE}/true.tar" .
cat > "${STAGE}/Containerfile" <<'EOF'
FROM scratch
COPY rootfs/ /
EOF

run_runner_case() {
  local name="$1"
  local mode="$2"     # import | build
  local cgroup="$3"   # cgroupfs | systemd
  local net="$4"      # none | pasta:--no-map-gw
  local storage="$5"  # cli-tmp | default-home

  local out_log="${LOG_DIR}/${name}.log"
  local rc=0
  local wd
  wd="$(mktemp -d /tmp/repro-case.XXXXXX)"
  mkdir -p "${wd}/graphroot" "${wd}/runroot"

  local -a pflags=()
  local xdg_rt="${wd}/runroot"
  if [[ "$storage" == "cli-tmp" ]]; then
    pflags=(
      --root "${wd}/graphroot"
      --runroot "${wd}/runroot"
      --cgroup-manager="$cgroup"
      --storage-driver=overlay
      --storage-opt=overlay.mount_program=/usr/bin/fuse-overlayfs
    )
  else
    mkdir -p "$HOME/.config/containers"
    cat > "$HOME/.config/containers/storage.conf" <<'EOF'
[storage]
driver = "overlay"
[storage.options.overlay]
mount_program = "/usr/bin/fuse-overlayfs"
EOF
    xdg_rt="/run/user/$(id -u)"
    pflags=(--cgroup-manager="$cgroup")
    XDG_RUNTIME_DIR="$xdg_rt" podman system reset -f >/dev/null 2>&1 || true
  fi

  {
    echo "=== CASE: $name (mode=$mode cgroup=$cgroup net=$net storage=$storage) ==="
    if [[ "$mode" == "import" ]]; then
      XDG_RUNTIME_DIR="$xdg_rt" podman "${pflags[@]}" import "${STAGE}/true.tar" "localhost/bisect-${name}:latest"
    else
      XDG_RUNTIME_DIR="$xdg_rt" podman "${pflags[@]}" build -t "localhost/bisect-${name}:latest" -f "${STAGE}/Containerfile" "${STAGE}"
    fi
    XDG_RUNTIME_DIR="$xdg_rt" podman "${pflags[@]}" run --rm \
      --network="$net" \
      --uidmap 0:65537:65536 --gidmap 0:65537:65536 \
      "localhost/bisect-${name}:latest" /bin/true
  } >"$out_log" 2>&1 || rc=$?

  if [[ "$storage" == "cli-tmp" ]]; then
    XDG_RUNTIME_DIR="$xdg_rt" podman "${pflags[@]}" system reset -f >/dev/null 2>&1 || true
  fi
  rm -rf "$wd" 2>/dev/null || true

  if (( rc == 0 )); then
    printf "%-30s PASS\n" "$name"
  else
    printf "%-30s FAIL (exit %d)\n" "$name" "$rc"
    tail -n 20 "$out_log" | sed 's/^/  | /'
  fi
  return "$rc"
}

OVERALL=0
run_runner_case "1-baseline-import"      import cgroupfs none              cli-tmp      || OVERALL=1
run_runner_case "2-build-tmp"            build  cgroupfs none              cli-tmp      || OVERALL=1
run_runner_case "3-build-pasta"          build  cgroupfs pasta:--no-map-gw cli-tmp      || OVERALL=1
run_runner_case "4-build-systemd"        build  systemd  none              cli-tmp      || OVERALL=1
run_runner_case "5-build-default-home"   build  systemd  none              default-home || OVERALL=1

# Cases 6-8: dedicated sublet-runtime user with 65536000 subids + linger + sudo -H -u
echo
echo "=== Setting up dedicated sublet-runtime user ==="
if ! id -u sublet-runtime >/dev/null 2>&1; then
  sudo useradd -m -s /usr/sbin/nologin -K SUB_UID_COUNT=65536000 -K SUB_GID_COUNT=65536000 sublet-runtime
fi
sudo loginctl enable-linger sublet-runtime
SR_UID="$(id -u sublet-runtime)"
sudo systemctl start "user@${SR_UID}.service" || true
grep '^sublet-runtime:' /etc/subuid /etc/subgid || true
chmod -R a+rX "$STAGE"

run_sr_case() {
  local name="$1"
  local net="$2"
  local use_fuse="$3" # yes | no
  local out_log="${LOG_DIR}/${name}.log"
  local rc=0

  (cd /tmp && sudo -H -u sublet-runtime env -i \
    HOME=/home/sublet-runtime \
    USER=sublet-runtime \
    LOGNAME=sublet-runtime \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    XDG_RUNTIME_DIR="/run/user/${SR_UID}" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${SR_UID}/bus" \
    bash -c '
      set -euo pipefail
      mkdir -p "$HOME/.config/containers"
      if [[ "$1" == "yes" ]]; then
        printf "[storage]\ndriver = \"overlay\"\n[storage.options.overlay]\nmount_program = \"/usr/bin/fuse-overlayfs\"\n" > "$HOME/.config/containers/storage.conf"
      else
        rm -f "$HOME/.config/containers/storage.conf"
      fi
      podman system reset -f >/dev/null 2>&1 || true
      podman info --format "graphDriver={{.Store.GraphDriverName}} graphRoot={{.Store.GraphRoot}} runRoot={{.Store.RunRoot}} opts={{.Store.GraphOptions}}"
      podman build -t "localhost/sr-test:latest" -f "$2/Containerfile" "$2"
      podman run --rm --network="$3" --uidmap 0:65537:65536 --gidmap 0:65537:65536 localhost/sr-test:latest /bin/true
    ' _ "$use_fuse" "$STAGE" "$net") >"$out_log" 2>&1 || rc=$?

  if (( rc == 0 )); then
    printf "%-30s PASS\n" "$name"
  else
    printf "%-30s FAIL (exit %d)\n" "$name" "$rc"
    tail -n 20 "$out_log" | sed 's/^/  | /'
  fi
  return "$rc"
}

run_sr_case "6-sr-fuse-none"    none              yes || OVERALL=1
run_sr_case "8-sr-native-none"  none              no  || OVERALL=1

# 9: Test sublet-runtime with 262144 subuids instead of 65536000
for f in /etc/subuid /etc/subgid; do
  sudo awk -F: '$1 != "sublet-runtime"' "$f" | sudo tee "${f}.tmp" >/dev/null
  echo "sublet-runtime:362144:262144" | sudo tee -a "${f}.tmp" >/dev/null
  sudo mv "${f}.tmp" "$f"
done
run_sr_case "9-sr-fuse-262k"    none              yes || OVERALL=1

# 10: Test runner with 65536000 subuids
for f in /etc/subuid /etc/subgid; do
  sudo awk -F: -v u="$USER" '$1 != u' "$f" | sudo tee "${f}.tmp" >/dev/null
  echo "${USER}:100000:65536000" | sudo tee -a "${f}.tmp" >/dev/null
  sudo mv "${f}.tmp" "$f"
done
run_runner_case "10-runner-fuse-65m" build systemd none default-home || OVERALL=1

exit "$OVERALL"
