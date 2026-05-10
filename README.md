# SidneyDeb — Debian Sid live ISO builder

Bootable hybrid **UEFI + BIOS** live ISO built with **`debootstrap`** into Debian **`sid`** (unstable):

- **`debootstrap sid`** plus configurable mirror and APT components (`main contrib non-free non-free-firmware` by default).
- **Live session** uses **`live-boot`** and the **`/live/`** layout (`filesystem.squashfs`, kernel, initrd).
- **Desktops**: Debian **tasksel** desktop tasks only.
  - Classic: `task-gnome-desktop`, `task-gnome-flashback-desktop`, `task-kde-desktop`, `task-xfce-desktop`, `task-lxde-desktop`, `task-lxqt-desktop`, `task-mate-desktop`, `task-cinnamon-desktop`.
  - Mobile / touch: `task-phosh-desktop` (GNOME-stack phone shell), `task-lomiri-desktop` (Unity8 / Ubuntu Touch successor), `task-lomiri-tablet` (Lomiri tuned for tablets).
  - Slug list and packages mirror [salsa.debian.org/installer-team/tasksel/tasks](https://salsa.debian.org/installer-team/tasksel/-/tree/master/tasks).
- **Kernel profiles** (installed as **image + headers** pairs):
  - `generic` — desktop / laptop / server (`linux-image-amd64` / `linux-headers-amd64`)
  - `rt` — real-time, low-latency workloads (`linux-image-rt-amd64` / `linux-headers-rt-amd64`)
  - `cloud` — VMs / cloud / virtualization (`linux-image-cloud-amd64` / `linux-headers-cloud-amd64`)

  Override with **`TARGET_KERNEL_PACKAGE`** for a single metapackage.
- **Installer**: Debian **`calamares-settings-debian`** (Calamares + Debian-maintained `/etc/calamares`).
- **Snapd is blocked** by an APT pin (`/etc/apt/preferences.d/no-snapd.pref`, priority `-10`) covering `snapd`, `snap-confine`, `snapd-xdg-open`, `ubuntu-core-launcher`, `gnome-software-plugin-snap`. APT will not install or pull these as dependencies. `squashfuse` is intentionally left available because it is a general-purpose squashfs FUSE helper and is not snap-specific.
- **`/etc/os-release` codename** is verified and, if it does not already report `sid`, rewritten to `VERSION_CODENAME=sid` (with `PRETTY_NAME="Debian GNU/Linux sid (unstable)"`) before the desktop task is installed.
- **Bundled base**: non-free firmware / microcode (`firmware-linux*`, `firmware-iwlwifi`, `firmware-realtek`, `firmware-atheros`, `intel-microcode`, `amd64-microcode`) plus a curated CLI toolset (diagnostics: `lshw inxi htop smartmontools pciutils usbutils lsof psmisc`; network: `openssh-client iputils-ping iproute2 dnsutils traceroute rsync`; archive: `zip unzip xz-utils bzip2 p7zip-full`; filesystems: `exfatprogs f2fs-tools ntfs-3g`; editors/utilities: `nano vim less tree bash-completion man-db manpages acpi acpid`).

## Outputs

From `scripts/`:

- `${TARGET_NAME:-sidneydeb-sid-<desktop>-amd64}.iso`
- Matching `.sha1` / `.sha256`

## Requirements

- Host: **Debian or a Debian derivative** with **`debian-archive-keyring`** (`sudo apt install debian-archive-keyring`).
- `sudo`, internet, amd64 mirror.

## Quick start

```bash
cd scripts/
./build.sh -
```

Non-interactive example:

```bash
./build.sh --kernel=generic --desktop=xfce --mirror=http://deb.debian.org/debian/ -
```

## Options (`scripts/build.sh`)

| CLI | Meaning |
| --- | ------- |
| `--mirror=URL` | Debian APT base (default `http://deb.debian.org/debian/`) |
| `--desktop=slug` | Classic: `gnome`, `gnome-flashback`, `kde`, `xfce`, `lxde`, `lxqt`, `mate`, `cinnamon`. Mobile / touch: `phosh`, `lomiri`, `lomiri-tablet` |
| `--kernel=generic|rt|cloud` | Kernel metapackage pair (image + headers) — see kernel profiles above |
| `--components comp …` | After `--components`, list components (quoted or multiple words) |

Environment:

| Variable | Role |
| --- | --- |
| `SIDNEYDEB_WORKSPACE` | Parent dir for the build `workspace/`. Defaults to `$XDG_CACHE_HOME/sidneydeb` (i.e. `~/.cache/sidneydeb`) so a fresh `./build.sh` does not drop gigabytes of build artifacts inside the repository. Override (e.g. `SIDNEYDEB_WORKSPACE="$(pwd)/.."`) to put the workspace anywhere else. |
| `TARGET_DEBIAN_SUITE` | Must be **`sid`** (default) |
| `TARGET_DEBIAN_COMPONENTS` | Space-separated APT components |
| `TARGET_KERNEL_PACKAGE` | Advanced: install only this kernel metapackage (no automatic headers pair) |
| `TARGET_NAME`, `GRUB_LIVEBOOT_LABEL`, `TARGET_PACKAGE_REMOVE` | Naming / manifest trims |
| `NO_CONFIRM=1` | Skip confirmation prompt |

Workspace default: `$XDG_CACHE_HOME/sidneydeb/workspace` (i.e. `~/.cache/sidneydeb/workspace` for the invoking user). The repository stays clean — no `workspace/` ever appears next to your checkout unless you explicitly set `SIDNEYDEB_WORKSPACE` to put it there.

## Concepts

Pipeline: **`setup_host`** → **`debootstrap`** → chroot APT + **`build_image`** (ISO tree under `/image`) → host **`mksquashfs`** + **`xorriso`**.

## License

GNU General Public License v2.0 — see `LICENSE`.
