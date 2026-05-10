# SidneyDeb — build scripts

**SidneyDeb** builds bootable **Debian unstable (`sid`)** hybrid live ISOs (UEFI and BIOS). This directory holds **`build.sh`**, which **debootstrap**s a minimal root, installs **live-boot**, a Debian **tasksel** desktop (classic: `gnome`, `gnome-flashback`, `kde`, `xfce`, `lxde`, `lxqt`, `mate`, `cinnamon`; mobile / touch: `phosh`, `lomiri`, `lomiri-tablet`), one of three Debian kernel profiles (`generic` for desktop / laptop / server, `rt` for real-time / low-latency, `cloud` for VMs / cloud / virtualization — image **and** headers in each case), **`calamares-settings-debian`**, then **squashfs** + **xorriso** to produce the image. **`snapd`** is pinned out via APT preferences so the resulting system stays snap-free.

---

## Who this is for

- **Beginners**: follow [Quick start](#quick-start) and [What `build.sh` does (big picture)](#what-buildsh-does-big-picture). You do not need to understand chroots to use the defaults.
- **Advanced users**: use [Partial runs](#partial-runs-subcommands-and-ranges), [Environment variables](#environment-variables), [Host phases](#host-phases-detailed), and [Chroot phases](#chroot-phases-detailed) to automate CI, swap mirrors, or debug a single phase.

The repository **[README](../README.md)** lists CLI flags and env vars in table form; this document explains **what the script actually does** and how the pieces connect.

---

## Quick start

Requirements (host machine): **Debian or a Debian derivative**, **`sudo`**, **`debian-archive-keyring`**, network access, enough disk for a workspace (several gigabytes).

```bash
cd scripts/
./build.sh -
```

- **Interactive terminal**: you may be prompted for **desktop** and **kernel profile** if you did not pass `--desktop` / `--kernel`.
- **Non-interactive** (CI, scripts): set **`NO_CONFIRM=1`** and pass **`--desktop`**, **`--kernel`**, and optionally **`--mirror`** (see below).

Example with explicit choices:

```bash
NO_CONFIRM=1 ./build.sh --kernel=generic --desktop=xfce --mirror=http://deb.debian.org/debian/ -
```

Outputs (in **`scripts/`**):

- **`${TARGET_NAME}.iso`** — default name is `sidneydeb-sid-<desktop>-amd64.iso` unless you set **`TARGET_NAME`**
- **`.sha256`** and **`.sha1`** checksum files next to the ISO

---

## What `build.sh` does (big picture)

1. **Host preparation** — installs tools (`debootstrap`, `squashfs-tools`, `xorriso`, …), picks a **workspace** directory, validates the OS and settings.
2. **Bootstrap** — creates a minimal **amd64** Debian **sid** root filesystem under the workspace (**chroot**).
3. **Chroot installation** — inside that root: APT sources, packages (live session, kernel, GRUB/shim, Calamares, desktop task, …), then builds the **ISO filesystem tree** under `/image` inside the chroot.
4. **ISO assembly** — back on the host: moves `/image` out, builds **`filesystem.squashfs`** from the chroot, runs **`xorriso`** to produce a **hybrid BIOS + UEFI** ISO, writes hashes, deletes the workspace.

Calamares configuration comes from Debian’s **`calamares-settings-debian`** package, not from this repository. To change branding, partitioning defaults, or squash paths, maintain overrides under **`/etc/calamares`** (or fork that package) and apply them in the chroot—for example by extending **`install_pkg`** logic in **`build.sh`** if you need reproducible ISO builds.

---

## Host phases (detailed)

These run **on your real machine** (with **`sudo`** where needed). Names match the script output and **`HOST_CMD`** in **`build.sh`**.

| Phase | Purpose |
| ----- | ------- |
| **`setup_host`** | `apt install` host dependencies; **removes any previous workspace** at **`WORKSPACE_DIR`**; creates **`WORKSPACE_DIR/chroot`**. |
| **`debootstrap`** | Populates **`WORKSPACE_DIR/chroot`** with **`debootstrap --arch=amd64 --variant=minbase sid`** from **`TARGET_DEBIAN_MIRROR`**. |
| **`run_chroot`** | Copies **`build.sh`** into the chroot, bind-mounts **`/dev`**, **`/run`**, **`proc`**, **`sys`**, **`pts`**, runs **`/root/build.sh --chroot-internal …`**, then unmounts and removes the copy. |
| **`build_iso`** | Moves **`chroot/image`** → **`workspace/image`**; **`mksquashfs`** the chroot into **`live/filesystem.squashfs`**; **`xorriso`** writes **`scripts/$TARGET_NAME.iso`**; **`sha256sum`/`sha1sum`**; **`clean_workspace`** deletes the workspace. |

---

## Chroot phases (detailed)

These run **inside the debootstrap tree** as **root**, invoked only via **`run_chroot`**. Names match **`CHROOT_CMD`** in **`build.sh`**.

| Phase | Purpose |
| ----- | ------- |
| **`chroot_prepare`** | Writes **`/etc/apt/sources.list`** (`TARGET_DEBIAN_MIRROR`, **`TARGET_DEBIAN_SUITE`** — must be **`sid`** — and **`TARGET_DEBIAN_COMPONENTS`**); installs **`/etc/apt/preferences.d/no-snapd.pref`** to block **`snapd`** (see [Snapd blocking](#snapd-blocking)); sets hostname to **`TARGET_NAME`**; base **`apt-get`** and **`dbus`/machine-id**; **`initctl`** divert for package scripts in chroot. |
| **`install_pkg`** | Full **`apt-get upgrade`** then three install batches: (1) live-boot / GRUB / shim / NetworkManager / locales / filesystem tooling; (2) firmware + microcode (see [Bundled base packages](#bundled-base-packages)); (3) curated CLI userspace (diagnostics, network, archive, editors). Installs **`TARGET_KERNEL_INSTALL_LIST`** and **`calamares-settings-debian`**, then runs **`ensure_sid_os_release`** (see [/etc/os-release codename](#etcos-release-codename)) and finally **`customize_image`** which installs the **task-\*-desktop** package for **`TARGET_DESKTOP`** and Plymouth (best effort); **`autoremove`**; locales; **`update-initramfs`** for the installed kernel(s). |
| **`build_image`** | Creates **`/image`** with **`/live/vmlinuz`**, **`initrd.img`**, GRUB **`grub.cfg`** (**`boot=live`**), optional Memtest assets, **`EFI/boot`** shim+GRUB, **`md5sum.txt`**, **`filesystem.manifest`** / **`filesystem.manifest-desktop`** (desktop manifest has lines removed for **`TARGET_PACKAGE_REMOVE`** packages such as **`calamares`** / live helpers). |
| **`finish_up`** | Cleans machine-id and chroot-specific hacks before squashfs capture. |

---

## Partial runs (subcommands and ranges)

**Syntax:**

```text
./build.sh [options] [start_cmd] [-] [end_cmd]
```

**Host commands** (in order): **`setup_host`**, **`debootstrap`**, **`run_chroot`**, **`build_iso`**.

- Run **only one** phase: `./build.sh debootstrap`
- Run **from A through B** (inclusive): `./build.sh setup_host - build_iso`  
  The **`-`** separates *start* and *end* command names.

Examples:

```bash
# Full pipeline (same as: ./build.sh - )
./build.sh setup_host - build_iso

# Re-run ISO step after manual edits inside chroot/image (advanced)
./build.sh build_iso
```

**Chroot commands** (internal; only via **`run_chroot`**): **`chroot_prepare`**, **`install_pkg`**, **`build_image`**, **`finish_up`**. To run a subset, you would temporarily adjust **`build.sh`** or run **`--chroot-internal`** manually—**not recommended** unless you know why **`run_chroot`** exists (mounts, env vars, cleanup).

---

## Command-line options

| Flag | Meaning |
| ---- | ------- |
| **`--mirror=URL`** | Debian APT base (overrides **`TARGET_DEBIAN_MIRROR`**). |
| **`--components`** `c1 c2 …` | Space-separated components after the flag (overrides **`TARGET_DEBIAN_COMPONENTS`**). |
| **`--kernel=generic|rt|cloud`** | Kernel **metapackage pair** (image + headers). **`generic`** = desktop / laptop / server, **`rt`** = real-time / low-latency, **`cloud`** = VMs / cloud / virtualization. |
| **`--desktop=<slug>`** | Debian **tasksel** desktop task. Classic: **`gnome`**, **`gnome-flashback`**, **`kde`**, **`xfce`**, **`lxde`**, **`lxqt`**, **`mate`**, **`cinnamon`**. Mobile / touch: **`phosh`**, **`lomiri`**, **`lomiri-tablet`**. Each slug maps to the corresponding **`task-*-desktop`** (or **`task-lomiri-tablet`**) task as defined in [salsa.debian.org/installer-team/tasksel/-/tree/master/tasks](https://salsa.debian.org/installer-team/tasksel/-/tree/master/tasks). |
| **`-h`**, **`--help`** | Short usage (lists commands and env hints). |

If **`stdin` is not a TTY** and you omit **`--kernel`** / **`TARGET_KERNEL_*`**, the script exits with an error—CI must pass kernel settings explicitly. Desktop defaults to **`gnome`** when unset in non-interactive mode.

---

## Environment variables

| Variable | Role |
| -------- | ---- |
| **`SIDNEYDEB_WORKSPACE`** | Parent directory for **`…/workspace`**. **Default**: **`$XDG_CACHE_HOME/sidneydeb/workspace`** so the build never writes inside the repository. Set this to relocate the workspace (e.g. **`SIDNEYDEB_WORKSPACE="$(pwd)/.."`** to keep it next to the repo). |
| **`TARGET_DEBIAN_SUITE`** | Must be **`sid`** (default). |
| **`TARGET_DEBIAN_MIRROR`** | APT **`deb`** line base URL. |
| **`TARGET_DEBIAN_COMPONENTS`** | e.g. **`main contrib non-free non-free-firmware`**. |
| **`TARGET_DESKTOP`** | Desktop slug (see **`--desktop`**). |
| **`TARGET_KERNEL_PROFILE`** | **`generic`**, **`rt`**, or **`cloud`** (ignored if **`TARGET_KERNEL_PACKAGE`** is set). |
| **`TARGET_KERNEL_PACKAGE`** | Single metapackage override instead of the image+headers pair. |
| **`TARGET_NAME`** | ISO basename without **`.iso`**; default **`sidneydeb-sid-<desktop>-amd64`**. |
| **`GRUB_LIVEBOOT_LABEL`** | GRUB menu text for the live entry. |
| **`TARGET_PACKAGE_REMOVE`** | Space-separated package names stripped from **`filesystem.manifest-desktop`** (default includes **`calamares`**, **`live-boot`**, …). |
| **`NO_CONFIRM=1`** | Skip **“Start build now?”** when **`stdin` is a TTY**. |
| **`NO_COLOR=1`** | Disable ANSI colors in script output. |

---

## Workspace

- **Default**: **`$XDG_CACHE_HOME/sidneydeb/workspace`** (i.e. **`~/.cache/sidneydeb/workspace`** for the invoking user, or **`/root/.cache/sidneydeb/workspace`** when run via **`sudo`** without preserving env). The workspace is intentionally kept **out of the repo** so a fresh `./build.sh` never drops several gigabytes of chroot/image data next to your source checkout.
- During the build the workspace contains **`chroot/`** and **`image/`** subdirectories. After a **successful** full run, **`build_iso`** removes the workspace; the ISO and checksums remain in **`scripts/`**.
- **Override** by setting **`SIDNEYDEB_WORKSPACE=DIR`** — the build will then use **`$DIR/workspace`**. Useful if you want the workspace next to the repo for inspection (e.g. `SIDNEYDEB_WORKSPACE="$(pwd)/.."`) or on a different disk.
- If the resolved workspace path lands on **`/mnt/*`**, **`/media/*`**, **9p**, or **drvfs** (Windows / WSL style mounts), the script prints a warning at startup; **`debootstrap`** and **`chroot`** mounts behave unpredictably on those filesystems. Set **`SIDNEYDEB_WORKSPACE`** to a Linux-native path in that case.

---

## Snapd blocking

`chroot_prepare` writes **`/etc/apt/preferences.d/no-snapd.pref`** before any `apt-get install`, pinning the snap stack at priority **`-10`**:

```text
Package: snapd snap-confine snapd-xdg-open ubuntu-core-launcher gnome-software-plugin-snap
Pin: release *
Pin-Priority: -10
```

A negative priority makes APT refuse to install these packages even as transitive dependencies. The pin file ships with the ISO, so installed systems remain snap-free unless an administrator removes it.

Note: **`squashfuse`** is intentionally **not** pinned — it is a general-purpose FUSE helper for squashfs images (live ISOs, AppImage tooling, archive inspection) and is independent of the snap stack.

---

## /etc/os-release codename

Right after Calamares is installed and before the desktop task is pulled in, **`install_pkg`** runs **`ensure_sid_os_release`**. It reads `/etc/os-release`, and if `VERSION_CODENAME` is missing or set to anything other than `sid` (Debian sid normally reports the next stable codename, e.g. `trixie`), the helper:

1. Materializes `/etc/os-release` from its `/usr/lib/os-release` symlink target if needed.
2. Sets `VERSION_CODENAME=sid` and `PRETTY_NAME="Debian GNU/Linux sid (unstable)"` (and updates `DEBIAN_VERSION_CODENAME` if present).

Doing this before the desktop task is installed means anything that captures the codename at install time (themes, OS-specific branding hooks, `lsb_release` consumers in DE post-install scripts) sees `sid`.

---

## Bundled base packages

Beyond live-boot, GRUB/shim, NetworkManager, locales, and the chosen `task-*-desktop`, **`install_pkg`** installs three curated batches:

- **Firmware + microcode** — `firmware-linux`, `firmware-linux-nonfree`, `firmware-misc-nonfree`, `firmware-iwlwifi`, `firmware-realtek`, `firmware-atheros`, `firmware-bnx2`, `firmware-bnx2x`, `firmware-libertas`, `intel-microcode`, `amd64-microcode`. The optional NIC firmware sub-batch is best-effort (some packages may be unavailable in **sid** at any given time).
- **Filesystem tooling** — `dosfstools`, `e2fsprogs`, `btrfs-progs`, `xfsprogs`, `ntfs-3g`, `exfatprogs`, `f2fs-tools`, `gparted`, `parted`, `mtools`, `binutils`, `squashfs-tools`.
- **Base userspace** — `bash-completion`, `man-db`, `manpages`, `less`, `tree`, `htop`, `lshw`, `inxi`, `pciutils`, `usbutils`, `lsof`, `psmisc`, `smartmontools`, `openssh-client`, `iputils-ping`, `iproute2`, `dnsutils`, `traceroute`, `rsync`, `zip`, `unzip`, `xz-utils`, `bzip2`, `p7zip-full`, `nano`, `vim`, `wget`, `curl`, `ca-certificates`, `git`, `acpi`, `acpid`, `tasksel`, `live-tools`, `live-config`, `live-config-systemd`.

`customize_image` is intentionally minimal: install the chosen `task-*-desktop` and (best effort) `plymouth` / `plymouth-label`. The base toolset lives in **`install_pkg`** so a desktop swap does not reinstall every utility.

---

## Troubleshooting

- **`sudo` password** — the script uses **`sudo`** when not root (mounts, **`debootstrap`**, **`chroot`**).
- **`debian-archive-keyring`** — required on the host so **`debootstrap`** can verify Debian archives.
- **Mirror / suite** — only **sid** is supported; wrong mirror or blocked network fails **`debootstrap`** or **`apt-get`** inside the chroot.
- **Calamares / unpack path** — Debian’s **`calamares-settings-debian`** expects live paths consistent with **`live-boot`**; if installation fails at unpack, compare **`unpackfs.conf`** to how this ISO exposes squashfs (see Debian docs or your overrides).

---

## Syntax summary

```text
./build.sh [options] [start_cmd] [-] [end_cmd]

Host commands: setup_host debootstrap run_chroot build_iso
```

Do **not** run **`./build.sh --chroot-internal`** on a normal machine unless you intend to operate inside an already prepared chroot as root; normal use is always **`run_chroot`** from the host.
