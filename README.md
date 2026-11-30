# Minimal reproducer: `mkdirat` returns `EINVAL` on userns `fuse-overlayfs` with `uidmapping` on Ubuntu 26.04 `linux-azure`

Minimal, self-contained reproducer repository for filing an upstream bug against Ubuntu's `linux-azure` kernel (and/or GitHub Actions' `ubuntu-26.04` runner image).

## Observed behavior

On GitHub Actions `ubuntu-26.04` runners running `7.0.0-1020-azure`, rootless `podman` using `fuse-overlayfs` with a UID slice (`--uidmap 0:65537:65536`) fails with `EINVAL` on `mkdirat`:

```text
[pid 12275] fchownat(AT_FDCWD, ".../merged", 65537, 65537, 0 <unfinished ...>
[pid 12285] fchown(9, 0, 0)             = 0
[pid 12275] <... fchownat resumed>)     = 0
[pid 12275] mkdirat(8, "etc", 0755)     = -1 EINVAL (Invalid argument)
```

Key observations:

1. `fchownat(AT_FDCWD, ".../merged", 65537, 65537, 0)` reaches `fuse-overlayfs` (`pid 12285`), which translates it to `fchown(9, 0, 0) = 0` and succeeds.
2. Immediately afterward, `mkdirat(8, "etc", 0755)` on the `fuse-overlayfs` mount fails with `-1 EINVAL` without `fuse-overlayfs` (`pid 12285`) executing any syscall.
3. No `mount_setattr` / `open_tree` (`MOUNT_ATTR_IDMAP`) syscalls are involved.
4. Identical userspace versions (`podman 5.7.0`, `crun 1.21`, `fuse-overlayfs 1.14`, `uidmap 1:4.17.4`, identical `storage.conf`) pass on Ubuntu 26.04 running `7.0.0-43-generic`.

## What this repo contains

| File | Purpose |
| --- | --- |
| `repro-fuse.sh` | Standalone reproducer (**no Podman**): `unshare` + `newuidmap`/`newgidmap` + `fuse-overlayfs -d` + `chown` + `mkdirat` (`O_PATH`, `O_DIRECTORY`, and path) across `no-uidmap`, `0:1000:1000`, and `0:65537:65536`. Captures both `fuse-overlayfs -d` FUSE opcode logs and interleaved `strace`. |
| `repro-podman.sh` | Minimal zero-network rootless Podman reproducer: imports a local `/bin/true` tarball and runs `no-uidmap`, `0:1000:1000`, and `0:65537:65536` with `overlay.mount_program=/usr/bin/fuse-overlayfs` under `strace`. |
| `collect-env.sh` | Prints kernel version, `/proc/version_signature`, package versions, relevant sysctls, active LSMs, `/boot/config-*` FUSE/userns/AppArmor options, subuid ranges, and backing filesystem type. |
| `.github/workflows/repro.yml` | Runs all scripts on `ubuntu-26.04` (`7.0.0-*-azure`) and `ubuntu-24.04` (control), writes a pass/fail summary, and uploads full logs as workflow artifacts. |

## Running locally

Install minimal dependencies (Debian/Ubuntu):

```bash
sudo apt-get update
sudo apt-get install -y fuse-overlayfs uidmap strace podman crun
```

To run the `0:65537:65536` case, the current user needs at least `131073` subordinate UIDs/GIDs in `/etc/subuid` and `/etc/subgid` (for example `youruser:100000:262144`). Without that, the `no-uidmap` and `uidmap-1000` cases still run and `uidmap-65537` is skipped cleanly.

```bash
./collect-env.sh
./repro-fuse.sh
./repro-podman.sh
```

Logs (`*.fuse-debug.log`, `*.strace.log`, `*.output.log`) are written under `./logs/`. Set `REPRO_BASE_DIR` to test a different backing filesystem (defaults to `/tmp`).

## Filing the upstream bug

- **Ubuntu `linux-azure` kernel (Launchpad):** https://bugs.launchpad.net/ubuntu/+source/linux-azure/+filebug (or run `ubuntu-bug linux-azure` on an affected VM).
- **GitHub Actions runner image (if runner-specific):** https://github.com/actions/runner-images/issues

Attach:
1. Output of `./collect-env.sh` from both the failing `linux-azure` kernel and a working `linux-generic` (or `ubuntu-24.04`) kernel.
2. Output and logs from `./repro-fuse.sh` (especially `logs/fuse/uidmap-65537.fuse-debug.log` and `logs/fuse/uidmap-65537.strace.log`), plus `./repro-podman.sh` if the standalone test differs.
3. Link to a GitHub Actions run of `.github/workflows/repro.yml`.
