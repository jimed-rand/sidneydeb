#!/bin/bash

set -e
set -o pipefail
set -u

SCRIPT_DIR="$(dirname "$(readlink -f "$0")")"
WORKSPACE_DIR=""
WORKSPACE_CHROOT=""
WORKSPACE_IMAGE=""
CHROOT_MOUNTS_ACTIVE=0
HOST_ABORT_CLEANUP_DONE=0
DATE="$(TZ="UTC" date +"%y%m%d-%H%M%S")"

# ---------------------------------------------------------------------------
# UI helpers
# ---------------------------------------------------------------------------
UI_USE_COLOR=0
if [[ -t 1 ]] && [[ "${TERM:-}" != "dumb" ]] && [[ -z "${NO_COLOR:-}" ]]; then
    UI_USE_COLOR=1
fi

function _ui_c() {
    if [[ "$UI_USE_COLOR" -eq 1 ]]; then
        printf '\033[%sm' "$1"
    fi
}

function _ui_r() {
    if [[ "$UI_USE_COLOR" -eq 1 ]]; then
        printf '\033[0m'
    fi
}

function ui_banner() {
    local title="$1"
    local bar="=================================================================="
    printf '\n'
    _ui_c '1;36'; printf '%s\n'     "$bar";   _ui_r
    _ui_c '1;36'; printf '  %s\n'   "$title"; _ui_r
    _ui_c '1;36'; printf '%s\n'     "$bar";   _ui_r
    printf '\n'
}

function ui_heading() {
    printf '\n'
    _ui_c '1;34'; printf -- '--- %s ---\n' "$1"; _ui_r
}

function ui_step() {
    local n="$1" total="$2" name="$3"
    printf '\n'
    _ui_c '1;33'; printf '[%d/%d] %s\n' "$n" "$total" "$name"; _ui_r
}

function ui_ok()   { _ui_c '32';   printf '  OK    %s\n' "$1"; _ui_r; }
function ui_warn() { _ui_c '33';   printf '  WARN  %s\n' "$1" >&2; _ui_r; }
function ui_err()  { _ui_c '1;31'; printf '  ERROR %s\n' "$1" >&2; _ui_r; }
function ui_info() { _ui_c '36';   printf '  info  %s\n' "$1"; _ui_r; }

function ui_kv() {
    printf '    %-22s %s\n' "$1" "$2"
}

function ui_confirm() {
    local prompt="${1:-Proceed?}"
    local default="${2:-y}"
    local hint yn
    if [[ "$default" == "y" ]]; then
        hint="[Y/n]"
    else
        hint="[y/N]"
    fi
    while true; do
        read -r -p "  ${prompt} ${hint}: " yn
        yn="${yn,,}"
        [[ -z "$yn" ]] && yn="$default"
        case "$yn" in
            y|yes) return 0 ;;
            n|no)  return 1 ;;
            *)     echo "  Please answer y or n." ;;
        esac
    done
}

HOST_CMD=(setup_host debootstrap run_chroot build_iso)
CHROOT_CMD=(chroot_prepare install_pkg build_image finish_up)

function host_priv() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

function default_target_package_remove() {
    echo "calamares live-boot live-boot-initramfs-tools discover laptop-detect os-prober"
}

function set_defaults() {
    export TARGET_DEBIAN_SUITE="${TARGET_DEBIAN_SUITE:-sid}"
    export TARGET_DEBIAN_MIRROR="${TARGET_DEBIAN_MIRROR:-http://deb.debian.org/debian/}"
    export TARGET_DEBIAN_COMPONENTS="${TARGET_DEBIAN_COMPONENTS:-main contrib non-free non-free-firmware}"
    export TARGET_KERNEL_PROFILE="${TARGET_KERNEL_PROFILE:-}"
    export TARGET_KERNEL_PACKAGE="${TARGET_KERNEL_PACKAGE:-}"
    export TARGET_DESKTOP="${TARGET_DESKTOP:-}"
    export TARGET_NAME="${TARGET_NAME:-}"
    export GRUB_LIVEBOOT_LABEL="${GRUB_LIVEBOOT_LABEL:-Try SidneyDeb (Debian sid) live}"
    export TARGET_INSTALLER="${TARGET_INSTALLER:-calamares}"
    export TARGET_PACKAGE_REMOVE="${TARGET_PACKAGE_REMOVE:-}"
}

function set_installer_and_manifest_defaults() {
    export TARGET_INSTALLER="${TARGET_INSTALLER:-calamares}"
    if [[ "${TARGET_INSTALLER}" != "calamares" ]]; then
        >&2 echo "TARGET_INSTALLER must be calamares (got: '${TARGET_INSTALLER}')."
        exit 1
    fi
    export TARGET_PACKAGE_REMOVE="${TARGET_PACKAGE_REMOVE:-$(default_target_package_remove)}"
}

function assert_debian_suite() {
    case "${TARGET_DEBIAN_SUITE:-}" in
        sid)
            return 0
            ;;
        *)
            >&2 echo "TARGET_DEBIAN_SUITE must be sid (got: '${TARGET_DEBIAN_SUITE:-}')."
            return 1
            ;;
    esac
}

function default_target_name() {
    echo "sidneydeb-sid-${TARGET_DESKTOP:-gnome}-amd64"
}

function task_package_for_desktop() {
    # Mapping of slugs -> Debian tasksel task package. Slug list mirrors the
    # generic (non-language-specific) desktop tasks in
    # https://salsa.debian.org/installer-team/tasksel/-/tree/master/tasks .
    case "$1" in
        gnome)            echo "task-gnome-desktop" ;;
        gnome-flashback)  echo "task-gnome-flashback-desktop" ;;
        kde|kde-plasma)   echo "task-kde-desktop" ;;
        xfce)             echo "task-xfce-desktop" ;;
        lxde)             echo "task-lxde-desktop" ;;
        lxqt)             echo "task-lxqt-desktop" ;;
        mate)             echo "task-mate-desktop" ;;
        cinnamon)         echo "task-cinnamon-desktop" ;;
        phosh)            echo "task-phosh-desktop" ;;
        lomiri)           echo "task-lomiri-desktop" ;;
        lomiri-tablet)    echo "task-lomiri-tablet" ;;
        *)
            >&2 echo "Unsupported desktop '${1}'."
            exit 1
            ;;
    esac
}

function normalize_desktop_variant() {
    local desktop="${TARGET_DESKTOP:-gnome}"
    desktop="${desktop,,}"
    case "$desktop" in
        kde-plasma|plasma)
            desktop="kde"
            ;;
        gnome-flashback|gnome_flashback|flashback)
            desktop="gnome-flashback"
            ;;
        plasma-mobile|kde-mobile)
            # Debian tasksel exposes the mobile-shaped GNOME-stack DE as phosh;
            # KDE's plasma-mobile is not a tasksel task. Aliasing plasma-mobile
            # would silently swap stacks, so reject it.
            >&2 echo "TARGET_DESKTOP=plasma-mobile is not a Debian tasksel task. Use phosh, lomiri, or lomiri-tablet for mobile/touch."
            exit 1
            ;;
        lomiri-phone|ubuntu-touch|unity8)
            desktop="lomiri"
            ;;
        tablet)
            desktop="lomiri-tablet"
            ;;
    esac
    if [[ ! "$desktop" =~ ^[a-z0-9-]+$ ]]; then
        >&2 echo "TARGET_DESKTOP must be one of: gnome gnome-flashback kde xfce lxde lxqt mate cinnamon phosh lomiri lomiri-tablet (got: '${TARGET_DESKTOP:-}')."
        exit 1
    fi
    case "$desktop" in
        gnome|gnome-flashback|kde|xfce|lxde|lxqt|mate|cinnamon|phosh|lomiri|lomiri-tablet)
            ;;
        *)
            >&2 echo "TARGET_DESKTOP must be a Debian tasksel desktop slug: gnome gnome-flashback kde xfce lxde lxqt mate cinnamon phosh lomiri lomiri-tablet. Got: '${TARGET_DESKTOP:-}'."
            exit 1
            ;;
    esac
    export TARGET_DESKTOP="$desktop"
}

function set_target_kernel_install_list() {
    if [[ -n "${TARGET_KERNEL_PACKAGE:-}" ]]; then
        export TARGET_KERNEL_INSTALL_LIST="${TARGET_KERNEL_PACKAGE}"
        return 0
    fi

    case "${TARGET_KERNEL_PROFILE:-}" in
        generic|rt|cloud)
            ;;
        *)
            >&2 echo "TARGET_KERNEL_PROFILE must be one of:"
            >&2 echo "  generic  desktop / laptop / server  (linux-image-amd64 + linux-headers-amd64)"
            >&2 echo "  rt       real-time, low-latency      (linux-image-rt-amd64 + linux-headers-rt-amd64)"
            >&2 echo "  cloud    VMs / cloud / virtualization (linux-image-cloud-amd64 + linux-headers-cloud-amd64)"
            >&2 echo "Got: '${TARGET_KERNEL_PROFILE:-}'."
            >&2 echo "Or set TARGET_KERNEL_PACKAGE to override with a single metapackage."
            exit 1
            ;;
    esac

    case "${TARGET_KERNEL_PROFILE}" in
        generic)
            export TARGET_KERNEL_INSTALL_LIST="linux-image-amd64 linux-headers-amd64"
            ;;
        rt)
            export TARGET_KERNEL_INSTALL_LIST="linux-image-rt-amd64 linux-headers-rt-amd64"
            ;;
        cloud)
            export TARGET_KERNEL_INSTALL_LIST="linux-image-cloud-amd64 linux-headers-cloud-amd64"
            ;;
    esac
}

function customize_image() {
    local task_pkg=""
    task_pkg="$(task_package_for_desktop "${TARGET_DESKTOP}")"
    ui_info "tasksel desktop task: ${task_pkg}"
    DEBIAN_FRONTEND=noninteractive apt-get install -y "$task_pkg"
    ui_info "boot splash: plymouth (best-effort)"
    DEBIAN_FRONTEND=noninteractive apt-get install -y plymouth plymouth-label || true
}

function check_settings() {
    assert_debian_suite || exit 1
    normalize_desktop_variant
}

function host_help() {
    if [[ -z "${1+x}" ]]; then
        echo "This script builds a bootable Debian Sid (live-boot) hybrid ISO."
        echo
    else
        echo "$1"
        echo
    fi
    echo "Supported commands: ${HOST_CMD[*]}"
    echo
    echo "Options:"
    echo "  --mirror=URL                  Debian APT mirror"
    echo "  --components c1 c2 ...        After this flag list components (until next option)."
    echo "  --kernel=generic|rt|cloud     Kernel profile (installs linux-image-* + linux-headers-*)"
    echo "                                  generic: desktop / laptop / server"
    echo "                                  rt:      real-time, low-latency workloads"
    echo "                                  cloud:   VMs / cloud / virtualization"
    echo "  --desktop=<slug>              Debian tasksel desktop task — one of:"
    echo "                                  classic: gnome gnome-flashback kde xfce lxde lxqt mate cinnamon"
    echo "                                  mobile:  phosh lomiri lomiri-tablet"
    echo "  SIDNEYDEB_WORKSPACE=DIR       Parent directory for workspace (defaults like upstream)"
    echo
    echo "Env overrides:"
    echo "  TARGET_DEBIAN_MIRROR  TARGET_DEBIAN_COMPONENTS TARGET_DESKTOP TARGET_KERNEL_PROFILE"
    echo "  TARGET_KERNEL_PACKAGE     Single metapackage override (skip image+headers pair)"
    echo "  TARGET_NAME GRUB_LIVEBOOT_LABEL TARGET_PACKAGE_REMOVE"
    echo
    echo "Syntax: $0 [options] [start_cmd] [-] [end_cmd]"
    echo
    exit 0
}

function host_find_index() {
    local i
    for ((i=0; i<${#HOST_CMD[*]}; i++)); do
        if [ "${HOST_CMD[i]}" == "$1" ]; then
            index=$i
            return
        fi
    done
    host_help "Command not found: $1"
}

function check_host_user() {
    local ID ID_LIKE
    if [[ ! -r /etc/os-release ]]; then
        >&2 echo "ERROR: Missing /etc/os-release."
        exit 1
    fi
    # shellcheck source=/dev/null
    . /etc/os-release
    if [[ "${ID:-}" != "debian" ]] && [[ "${ID_LIKE:-}" != *debian* ]]; then
        >&2 echo "ERROR: Run on Debian or a Debian derivative (need Debian-style APT and debootstrap)."
        exit 1
    fi
    if ! dpkg -s debian-archive-keyring &>/dev/null; then
        >&2 echo "ERROR: Install debian-archive-keyring before building:"
        >&2 echo "  sudo apt install debian-archive-keyring"
        exit 1
    fi
}

function ensure_workspace_root() {
    host_priv mkdir -p "$WORKSPACE_DIR"
}

function clean_workspace() {
    if [[ -e "$WORKSPACE_DIR" ]]; then
        ui_info "removing workspace at $WORKSPACE_DIR"
        host_priv rm -rf "$WORKSPACE_DIR"
    fi
}

function chroot_enter_setup() {
    host_priv mount --bind /dev "$WORKSPACE_CHROOT/dev"
    host_priv mount --bind /run "$WORKSPACE_CHROOT/run"
    host_priv chroot "$WORKSPACE_CHROOT" mount none -t proc /proc
    host_priv chroot "$WORKSPACE_CHROOT" mount none -t sysfs /sys
    # devpts inside the chroot needs explicit gid/mode/ptmxmode options;
    # without ptmxmode=666, /dev/pts/ptmx is opened with mode 000 and any
    # unprivileged openpty() call (e.g. from dpkg maintainer scripts that
    # allocate a PTY) fails with EACCES inside the chroot.
    host_priv chroot "$WORKSPACE_CHROOT" \
        mount -t devpts -o nosuid,noexec,gid=5,mode=620,ptmxmode=666 devpts /dev/pts
    CHROOT_MOUNTS_ACTIVE=1
}

function chroot_exit_teardown() {
    CHROOT_MOUNTS_ACTIVE=0
    [[ -z "${WORKSPACE_CHROOT:-}" ]] && return 0
    host_priv umount -l "$WORKSPACE_CHROOT/dev/pts" 2>/dev/null || true
    host_priv umount -l "$WORKSPACE_CHROOT/proc" 2>/dev/null || true
    host_priv umount -l "$WORKSPACE_CHROOT/sys" 2>/dev/null || true
    host_priv umount -l "$WORKSPACE_CHROOT/run" 2>/dev/null || true
    host_priv umount -l "$WORKSPACE_CHROOT/dev" 2>/dev/null || true
}

function host_abort_cleanup() {
    if [[ "${HOST_ABORT_CLEANUP_DONE:-0}" -eq 1 ]]; then
        return 0
    fi
    HOST_ABORT_CLEANUP_DONE=1
    ui_warn "aborting: unmounting chroot bind mounts and removing workspace"
    chroot_exit_teardown || true
    if [[ -n "${WORKSPACE_DIR:-}" ]]; then
        clean_workspace || true
    fi
}

function host_build_exit_trap() {
    local _st=$?
    if [[ "$_st" -ne 0 ]] && [[ "${HOST_ABORT_CLEANUP_DONE:-0}" -eq 0 ]]; then
        host_abort_cleanup
    fi
    exit "$_st"
}

function host_build_int_trap() {
    if [[ "${HOST_ABORT_CLEANUP_DONE:-0}" -eq 1 ]]; then exit 130; fi
    host_abort_cleanup
    exit 130
}

function host_build_term_trap() {
    if [[ "${HOST_ABORT_CLEANUP_DONE:-0}" -eq 1 ]]; then exit 143; fi
    host_abort_cleanup
    exit 143
}

function setup_host() {
    ui_heading "Host: setup_host"
    ui_info "installing host build dependencies"
    host_priv apt update
    host_priv apt install -y debootstrap squashfs-tools xorriso debian-archive-keyring
    ui_info "clearing previous workspace and creating chroot directory"
    clean_workspace
    ensure_workspace_root
    host_priv mkdir -p "$WORKSPACE_CHROOT"
    ui_ok "host ready"
}

function debootstrap() {
    ui_heading "Host: debootstrap (Debian ${TARGET_DEBIAN_SUITE} -> chroot)"
    ui_info "running debootstrap --arch=amd64 --variant=minbase from ${TARGET_DEBIAN_MIRROR}"
    host_priv debootstrap --arch=amd64 --variant=minbase \
        "${TARGET_DEBIAN_SUITE}" "$WORKSPACE_CHROOT" "${TARGET_DEBIAN_MIRROR}"
    ui_ok "debootstrap done"
}

function run_chroot() {
    ui_heading "Host: run_chroot (configure root filesystem)"
    ui_info "binding /dev /run /proc /sys /pts and entering chroot"
    chroot_enter_setup
    host_priv cp "$SCRIPT_DIR/build.sh" "$WORKSPACE_CHROOT/root/build.sh"
    host_priv chroot "$WORKSPACE_CHROOT" /usr/bin/env \
        DEBIAN_FRONTEND="${DEBIAN_FRONTEND:-readline}" \
        TARGET_DEBIAN_SUITE="${TARGET_DEBIAN_SUITE}" \
        TARGET_DEBIAN_MIRROR="${TARGET_DEBIAN_MIRROR}" \
        TARGET_DEBIAN_COMPONENTS="${TARGET_DEBIAN_COMPONENTS}" \
        TARGET_KERNEL_PROFILE="${TARGET_KERNEL_PROFILE:-}" \
        TARGET_KERNEL_PACKAGE="${TARGET_KERNEL_PACKAGE:-}" \
        TARGET_KERNEL_INSTALL_LIST="${TARGET_KERNEL_INSTALL_LIST:-}" \
        TARGET_DESKTOP="${TARGET_DESKTOP:-gnome}" \
        TARGET_NAME="${TARGET_NAME}" \
        GRUB_LIVEBOOT_LABEL="${GRUB_LIVEBOOT_LABEL}" \
        TARGET_INSTALLER="${TARGET_INSTALLER:-calamares}" \
        TARGET_PACKAGE_REMOVE="${TARGET_PACKAGE_REMOVE}" \
        /root/build.sh --chroot-internal -

    host_priv rm -f "$WORKSPACE_CHROOT/root/build.sh"
    chroot_exit_teardown
    ui_ok "chroot phases complete"
}

function write_iso_hashes() {
    local iso_path="$SCRIPT_DIR/$TARGET_NAME.iso"
    ui_info "writing SHA-1 and SHA-256 checksums next to the ISO"
    (
        cd "$SCRIPT_DIR"
        sha1sum "$TARGET_NAME.iso" > "$(basename "$iso_path.sha1")"
        sha256sum "$TARGET_NAME.iso" > "$(basename "$iso_path.sha256")"
    )
}

function build_iso() {
    ui_heading "Host: build_iso (squashfs + xorriso hybrid image)"
    ensure_workspace_root
    host_priv rm -rf "$WORKSPACE_IMAGE"
    host_priv mv "$WORKSPACE_CHROOT/image" "$WORKSPACE_IMAGE"

    host_priv mkdir -p "$WORKSPACE_IMAGE/live"

    ui_info "compressing chroot into live/filesystem.squashfs (xz)"
    host_priv mksquashfs "$WORKSPACE_CHROOT" "$WORKSPACE_IMAGE/live/filesystem.squashfs" \
        -noappend -no-duplicates -no-recovery \
        -wildcards \
        -comp xz -b 1M -Xdict-size 100% \
        -e "var/cache/apt/archives/*" \
        -e "root/*" \
        -e "root/.*" \
        -e "tmp/*" \
        -e "tmp/.*" \
        -e "swapfile" \
        -e "image"

    printf "%s" "$(host_priv du -sx --block-size=1 "$WORKSPACE_CHROOT" | cut -f1)" | host_priv tee "$WORKSPACE_IMAGE/live/filesystem.size" >/dev/null

    local boot_hybrid_img="$WORKSPACE_CHROOT/usr/lib/grub/i386-pc/boot_hybrid.img"
    if [[ ! -f "$boot_hybrid_img" ]]; then
        >&2 echo "Missing $boot_hybrid_img."
        exit 1
    fi
    if [[ ! -f "$WORKSPACE_IMAGE/boot/grub/bios.img" ]] || [[ ! -f "$WORKSPACE_IMAGE/boot/grub/efiboot.img" ]]; then
        >&2 echo "Missing BIOS/EFI boot images under /image/boot/grub/."
        exit 1
    fi

    local iso_volid
    iso_volid="$(printf '%s' "$TARGET_NAME" \
        | tr '[:lower:]' '[:upper:]' \
        | tr -c 'A-Z0-9_' '_' \
        | cut -c1-32)"

    pushd "$WORKSPACE_IMAGE" >/dev/null

    local esp_type_guid="28732ac11ff8d211ba4b00a0c93ec93b"
    local iso_mbr_type_guid="a2a0d0ebe5b9334487c068b6b72699c7"

    ui_info "running xorriso to assemble hybrid BIOS+UEFI ISO ($iso_volid)"
    host_priv xorriso \
        -as mkisofs \
        -r -V "$iso_volid" \
        -J -joliet-long \
        -l \
        -iso-level 3 \
        -full-iso9660-filenames \
        -o "$SCRIPT_DIR/$TARGET_NAME.iso" \
        \
        --grub2-mbr "$boot_hybrid_img" \
        -partition_offset 16 \
        --mbr-force-bootable \
        -append_partition 2 "$esp_type_guid" boot/grub/efiboot.img \
        -appended_part_as_gpt \
        -iso_mbr_part_type "$iso_mbr_type_guid" \
        \
        -c boot.catalog \
        -b boot/grub/bios.img \
            -no-emul-boot \
            -boot-load-size 4 \
            -boot-info-table \
            --grub2-boot-info \
        -eltorito-alt-boot \
        -e '--interval:appended_partition_2:all::' \
            -no-emul-boot \
        \
        .

    popd >/dev/null

    write_iso_hashes
    clean_workspace
    ui_ok "ISO ready: $SCRIPT_DIR/$TARGET_NAME.iso"
}

function write_debian_sources_list() {
    local comp="${TARGET_DEBIAN_COMPONENTS//$'\n'/ }"
    cat <<EOF > /etc/apt/sources.list
deb ${TARGET_DEBIAN_MIRROR} ${TARGET_DEBIAN_SUITE} ${comp}
deb-src ${TARGET_DEBIAN_MIRROR} ${TARGET_DEBIAN_SUITE} ${comp}
EOF
}

function resolve_suite_choice() {
    if [[ -z "${TARGET_DEBIAN_SUITE:-}" ]]; then
        export TARGET_DEBIAN_SUITE=sid
    fi
    assert_debian_suite || exit 1
}

function interactive_kernel_pick() {
    if [[ ! -t 0 ]]; then
        ui_err "No TTY; use --kernel=generic|rt|cloud."
        exit 1
    fi
    ui_heading "Kernel profile (Debian metapackages, image + headers)"
    printf '    %-9s %s\n' "1) generic" "desktop / laptop / server"
    printf '    %-9s   %s\n' ""          "linux-image-amd64 + linux-headers-amd64"
    printf '    %-9s %s\n' "2) rt"      "real-time, low-latency workloads"
    printf '    %-9s   %s\n' ""          "linux-image-rt-amd64 + linux-headers-rt-amd64"
    printf '    %-9s %s\n' "3) cloud"   "VMs / cloud / virtualization (minimal driver set)"
    printf '    %-9s   %s\n' ""          "linux-image-cloud-amd64 + linux-headers-cloud-amd64"
    local choice
    while true; do
        read -r -p "  Kernel [1/2/3, Enter=1]: " choice
        case "${choice,,}" in
            ""|1|g|generic) export TARGET_KERNEL_PROFILE="generic"; break ;;
            2|r|rt) export TARGET_KERNEL_PROFILE="rt"; break ;;
            3|c|cloud) export TARGET_KERNEL_PROFILE="cloud"; break ;;
            *)
                ui_warn "Invalid selection: '$choice'."
                ;;
        esac
    done
    ui_ok "TARGET_KERNEL_PROFILE=$TARGET_KERNEL_PROFILE"
}

function resolve_kernel_choice() {
    if [[ -n "${TARGET_KERNEL_PACKAGE:-}" ]]; then
        return 0
    fi
    if [[ -n "${TARGET_KERNEL_PROFILE:-}" ]]; then
        return 0
    fi
    if [[ -t 0 ]]; then
        interactive_kernel_pick
        return 0
    fi
    >&2 echo "Set TARGET_KERNEL_PROFILE=generic|rt|cloud or TARGET_KERNEL_PACKAGE=<metapkg>."
    exit 1
}

function interactive_desktop_pick() {
    if [[ ! -t 0 ]]; then
        ui_err "No TTY; use --desktop=<slug>."
        exit 1
    fi
    ui_heading "Desktop (Debian tasksel desktop tasks)"
    echo "  Standard / classic desktops:"
    printf '    %-22s %s\n' "1) Cinnamon"        "modern fork of GNOME Shell — task-cinnamon-desktop"
    printf '    %-22s %s\n' "2) GNOME"           "default Debian desktop — task-gnome-desktop"
    printf '    %-22s %s\n' "3) GNOME Flashback" "classic panel UX over GNOME — task-gnome-flashback-desktop"
    printf '    %-22s %s\n' "4) KDE Plasma"      "feature-rich Qt desktop — task-kde-desktop"
    printf '    %-22s %s\n' "5) LXDE"            "lightweight GTK desktop — task-lxde-desktop"
    printf '    %-22s %s\n' "6) LXQt"            "lightweight Qt desktop — task-lxqt-desktop"
    printf '    %-22s %s\n' "7) MATE"            "GNOME 2 continuation — task-mate-desktop"
    printf '    %-22s %s\n' "8) XFCE"            "lightweight, traditional — task-xfce-desktop"
    echo "  Mobile / touch shells:"
    printf '    %-22s %s\n' "9) Phosh"           "GNOME-based phone shell (Librem 5, PinePhone) — task-phosh-desktop"
    printf '    %-22s %s\n' "10) Lomiri"         "Ubuntu-Touch / Unity8 successor (phone) — task-lomiri-desktop"
    printf '    %-22s %s\n' "11) Lomiri Tablet"  "Lomiri tuned for tablet form factor — task-lomiri-tablet"

    local choice
    while true; do
        read -r -p "  Desktop [1-11; Enter=2 GNOME]: " choice
        case "${choice,,}" in
            ""|2|g|gnome) export TARGET_DESKTOP="gnome"; break ;;
            1|c|cinnamon) export TARGET_DESKTOP="cinnamon"; break ;;
            3|f|flashback|gnome-flashback) export TARGET_DESKTOP="gnome-flashback"; break ;;
            4|k|kde|kde-plasma|plasma) export TARGET_DESKTOP="kde"; break ;;
            5|lxde|l) export TARGET_DESKTOP="lxde"; break ;;
            6|q|lxqt) export TARGET_DESKTOP="lxqt"; break ;;
            7|m|mate) export TARGET_DESKTOP="mate"; break ;;
            8|x|xfce) export TARGET_DESKTOP="xfce"; break ;;
            9|p|phosh) export TARGET_DESKTOP="phosh"; break ;;
            10|lomiri|ubuntu-touch|unity8) export TARGET_DESKTOP="lomiri"; break ;;
            11|tablet|lomiri-tablet) export TARGET_DESKTOP="lomiri-tablet"; break ;;
            *) ui_warn "Invalid selection." ;;
        esac
    done
    ui_ok "TARGET_DESKTOP=$TARGET_DESKTOP"
}

function resolve_desktop_choice() {
    [[ -n "${TARGET_DESKTOP:-}" ]] && return 0
    if [[ -t 0 ]]; then
        interactive_desktop_pick
        return 0
    fi
    export TARGET_DESKTOP=gnome
}

# Until ensure_workspace_root runs, paths like ~/.cache/sidneydeb may not exist
# yet. `df -T` exits non-zero on a missing path and, with pipefail, would abort
# the whole script right after printing the workspace line.
function _sidneydeb_existing_path_anchor() {
    local a="$1"
    while [[ -n "$a" ]] && [[ ! -e "$a" ]] && [[ "$a" != "/" ]]; do
        a="$(dirname "$a")"
    done
    [[ -z "$a" ]] && a="/"
    printf '%s\n' "$a"
}

function _sidneydeb_df_fstype_col2_or_empty() {
    local tbl
    tbl="$(df -T "$(_sidneydeb_existing_path_anchor "$1")" 2>/dev/null)" || return 0
    printf '%s\n' "$tbl" | awk 'NR==2 {print $2}'
}

function _sidneydeb_fstype_bad_for_workspace() {
    local t="${1:-}"
    t="${t,,}"
    [[ -z "$t" ]] && return 1
    case "$t" in
        9p|virtiofs|drvfs|cifs|cvmfs|fuseblk|fuse.sshfs|nfs)
            return 0
            ;;
    esac
    [[ "$t" == fuse* ]] && return 0
    [[ "$t" == smb* ]] && return 0
    return 1
}

function resolve_workspace_paths() {
    # Default: hide the build workspace under the user's XDG cache so a fresh
    # `./build.sh` never drops a multi-GB chroot/image tree next to the source
    # checkout. Users who want it in-repo (or anywhere else) set
    # SIDNEYDEB_WORKSPACE explicitly, e.g. SIDNEYDEB_WORKSPACE="$PWD/..".
    local _cache="${XDG_CACHE_HOME:-${HOME:-/root}/.cache}"
    local repo_root
    repo_root="$(cd "$(dirname "$SCRIPT_DIR")" && pwd)"

    if [[ -n "${SIDNEYDEB_WORKSPACE:-}" ]]; then
        WORKSPACE_DIR="${SIDNEYDEB_WORKSPACE%/}/workspace"
        ui_info "Workspace (SIDNEYDEB_WORKSPACE override): $WORKSPACE_DIR"
    else
        WORKSPACE_DIR="$_cache/sidneydeb/workspace"
        local repo_fs_type
        repo_fs_type="$(_sidneydeb_df_fstype_col2_or_empty "$repo_root")"
        if _sidneydeb_fstype_bad_for_workspace "$repo_fs_type"; then
            WORKSPACE_DIR="/var/tmp/sidneydeb-${USER:-user}/workspace"
            ui_info "Workspace (source on virtiofs/shared fs type ${repo_fs_type:-unknown}; VM-local path): $WORKSPACE_DIR"
        else
            ui_info "Workspace (default, kept out of $repo_root): $WORKSPACE_DIR"
        fi
    fi

    # Warn if workspace lives somewhere debootstrap/bind-mounts choke (WSL drag,
    # virtiofs/KVM shares, Linux 9p, etc.).
    local ws_fs_type ws_fs_lower
    ws_fs_type="$(_sidneydeb_df_fstype_col2_or_empty "$WORKSPACE_DIR")"
    ws_fs_lower="$(printf '%s' "$ws_fs_type" | tr '[:upper:]' '[:lower:]')"
    if [[ "$WORKSPACE_DIR" == /mnt/* ]] || [[ "$WORKSPACE_DIR" == /media/* ]] \
       || _sidneydeb_fstype_bad_for_workspace "$ws_fs_type"; then
        ui_warn "Workspace at $WORKSPACE_DIR sees filesystem type '${ws_fs_type:-unknown}' (or /mnt,/media prefix); debootstrap/chroot often fail here. Prefer a VM-native directory (unset SIDNEYDEB_WORKSPACE for virtiofs repos, use /var/tmp, or SIDNEYDEB_WORKSPACE=/var/tmp/foo)."
    fi

    WORKSPACE_CHROOT="$WORKSPACE_DIR/chroot"
    WORKSPACE_IMAGE="$WORKSPACE_DIR/image"
    if [[ "${TMPDIR:-}" == /mnt/* ]] || [[ "${TMPDIR:-}" == /media/* ]]; then
        export TMPDIR=/tmp
    fi
}

function print_build_summary() {
    ui_heading "Build configuration"
    ui_kv "Debian suite" "${TARGET_DEBIAN_SUITE:-?}"
    ui_kv "Components"    "${TARGET_DEBIAN_COMPONENTS:-?}"
    if [[ -n "${TARGET_KERNEL_PACKAGE:-}" ]]; then
        ui_kv "Kernel" "${TARGET_KERNEL_PACKAGE} (single override)"
    else
        ui_kv "Kernel profile" "${TARGET_KERNEL_PROFILE:-?}  (${TARGET_KERNEL_INSTALL_LIST:-})"
    fi
    ui_kv "Desktop slug" "${TARGET_DESKTOP:-?}  ($(task_package_for_desktop "${TARGET_DESKTOP:-gnome}"))"
    ui_kv "Installer"   "calamares-settings-debian"
    ui_kv "Target name" "${TARGET_NAME:-?}"
    ui_kv "Mirror"      "${TARGET_DEBIAN_MIRROR:-?}"
    ui_kv "Workspace"   "${WORKSPACE_DIR:-?}"
    ui_kv "Output ISO"  "${SCRIPT_DIR}/${TARGET_NAME:-sidneydeb}.iso"
    echo
}

function print_build_result() {
    local iso_path="${SCRIPT_DIR}/${TARGET_NAME:-sidneydeb}.iso"
    if [[ ! -f "$iso_path" ]]; then
        ui_heading "Build finished"
        ui_info "No ISO at $iso_path (partial run?)."
        return 0
    fi
    local size
    size="$(du -h --apparent-size "$iso_path" 2>/dev/null | awk '{print $1}')"
    ui_heading "Build complete"
    ui_kv "ISO" "$iso_path"
    ui_kv "Size" "${size:-unknown}"
    [[ -f "$iso_path.sha256" ]] && ui_kv "SHA256" "$(awk '{print $1}' "$iso_path.sha256")"
    echo
    echo "  QEMU UEFI:"
    echo "    qemu-system-x86_64 -m 4G -enable-kvm -cdrom \"$iso_path\" -bios /usr/share/OVMF/OVMF_CODE.fd"
}

function host_main() {
    local cli_kernel="" cli_mirror="" cli_desktop=""
    local cli_components=()
    local args=()

    set_defaults

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --kernel=generic|--kernel=rt|--kernel=cloud)
                cli_kernel="${1#--kernel=}"
                shift
                ;;
            --kernel)
                cli_kernel="$2"
                shift 2
                ;;
            --mirror=*)
                cli_mirror="${1#--mirror=}"
                shift
                ;;
            --mirror)
                cli_mirror="$2"
                shift 2
                ;;
            --desktop=*)
                cli_desktop="${1#--desktop=}"
                shift
                ;;
            --desktop)
                cli_desktop="$2"
                shift 2
                ;;
            --components)
                shift
                while [[ $# -gt 0 && "$1" != -* ]]; do
                    cli_components+=("$1")
                    shift
                done
                ;;
            --components=*)
                IFS=' ' read -r -a cli_components <<< "${1#--components=}"
                shift
                ;;
            -h|--help)
                host_help
                ;;
            *)
                args+=("$1")
                shift
                ;;
        esac
    done
    set -- "${args[@]}"

    cd "$SCRIPT_DIR"
    resolve_workspace_paths

    ui_banner "SidneyDeb — Debian Sid live ISO"
    ui_kv "Script" "$0"
    HOST_ABORT_CLEANUP_DONE=0
    trap host_build_exit_trap EXIT
    trap host_build_int_trap INT
    trap host_build_term_trap TERM

    resolve_suite_choice
    [[ -n "$cli_mirror" ]] && export TARGET_DEBIAN_MIRROR="$cli_mirror"
    if ((${#cli_components[@]})); then
        export TARGET_DEBIAN_COMPONENTS="${cli_components[*]}"
    fi
    [[ -n "$cli_kernel" ]] && export TARGET_KERNEL_PROFILE="$cli_kernel"
    [[ -n "$cli_desktop" ]] && export TARGET_DESKTOP="$cli_desktop"

    set_installer_and_manifest_defaults

    resolve_desktop_choice
    normalize_desktop_variant
    resolve_kernel_choice

    if [[ -z "${TARGET_NAME:-}" ]]; then
        TARGET_NAME="$(default_target_name)"
        export TARGET_NAME
    fi

    check_settings
    set_target_kernel_install_list
    check_host_user

    if [[ $# == 0 ]]; then set -- "-"; fi
    if [[ $# > 3 ]]; then host_help; fi

    local dash_flag=false start_index=0 end_index=${#HOST_CMD[*]} ii index
    for ii in "$@"; do
        if [[ $ii == "-" ]]; then dash_flag=true; continue; fi
        host_find_index "$ii"
        if [[ $dash_flag == false ]]; then start_index=$index; else end_index=$((index + 1)); fi
    done
    [[ $dash_flag == false ]] && end_index=$((start_index + 1))

    print_build_summary
    ui_info "Phases to run: ${HOST_CMD[*]:$start_index:$((end_index - start_index))}"
    echo

    if [[ -t 0 ]] && [[ "${NO_CONFIRM:-0}" != "1" ]]; then
        if ! ui_confirm "Start build now?" y; then
            ui_info "Cancelled."
            exit 0
        fi
    fi

    local i total=$((end_index - start_index))
    for ((i=start_index; i<end_index; i++)); do
        ui_step "$((i - start_index + 1))" "$total" "${HOST_CMD[i]}"
        "${HOST_CMD[i]}"
    done

    print_build_result
}

function ensure_sid_os_release() {
    local current_codename=""
    if [[ -e /etc/os-release ]]; then
        current_codename="$(awk -F= '/^VERSION_CODENAME=/{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null || true)"
        if [[ "$current_codename" == "sid" ]]; then
            ui_info "/etc/os-release already reports VERSION_CODENAME=sid"
            return 0
        fi
    fi

    ui_info "rewriting /etc/os-release to report sid (was '${current_codename:-unset}')"

    if [[ -L /etc/os-release ]]; then
        local resolved
        resolved="$(readlink -f /etc/os-release || true)"
        rm -f /etc/os-release
        if [[ -n "$resolved" && -r "$resolved" ]]; then
            cp "$resolved" /etc/os-release
        fi
    fi

    if [[ ! -f /etc/os-release ]]; then
        cat > /etc/os-release <<'EOF'
PRETTY_NAME="Debian GNU/Linux sid (unstable)"
NAME="Debian GNU/Linux"
ID=debian
HOME_URL="https://www.debian.org/"
SUPPORT_URL="https://www.debian.org/support"
BUG_REPORT_URL="https://bugs.debian.org/"
EOF
    fi

    if grep -q '^VERSION_CODENAME=' /etc/os-release; then
        sed -i 's/^VERSION_CODENAME=.*/VERSION_CODENAME=sid/' /etc/os-release
    else
        printf '%s\n' 'VERSION_CODENAME=sid' >> /etc/os-release
    fi

    if grep -q '^DEBIAN_VERSION_CODENAME=' /etc/os-release; then
        sed -i 's/^DEBIAN_VERSION_CODENAME=.*/DEBIAN_VERSION_CODENAME=sid/' /etc/os-release
    fi

    if grep -q '^PRETTY_NAME=' /etc/os-release; then
        sed -i 's|^PRETTY_NAME=.*|PRETTY_NAME="Debian GNU/Linux sid (unstable)"|' /etc/os-release
    else
        printf '%s\n' 'PRETTY_NAME="Debian GNU/Linux sid (unstable)"' >> /etc/os-release
    fi

    chmod 0644 /etc/os-release
    ui_ok "/etc/os-release now reports VERSION_CODENAME=sid"
}

function pin_block_snapd() {
    install -d -m 0755 /etc/apt/preferences.d
    cat > /etc/apt/preferences.d/no-snapd.pref <<'EOF'
# Managed by SidneyDeb build.sh — refuse to install snapd or any of its
# entry-point packages on Debian. Negative priority means apt will not install
# these as direct targets nor pull them in as dependencies. squashfuse is NOT
# pinned: it is a general-purpose FUSE helper for squashfs images and is useful
# outside of snapd.
Package: snapd snap-confine snapd-xdg-open ubuntu-core-launcher gnome-software-plugin-snap
Pin: release *
Pin-Priority: -10
EOF
    chmod 0644 /etc/apt/preferences.d/no-snapd.pref
}

function chroot_prepare() {
    ui_heading "Chroot: chroot_prepare"
    ui_info "writing /etc/apt/sources.list (${TARGET_DEBIAN_SUITE} @ ${TARGET_DEBIAN_MIRROR})"
    write_debian_sources_list

    ui_info "blocking snapd via /etc/apt/preferences.d/no-snapd.pref"
    pin_block_snapd

    export DEBIAN_FRONTEND=noninteractive
    echo "$TARGET_NAME" > /etc/hostname
    ui_info "bootstrapping base apt + dbus machine-id"
    apt-get update
    apt-get install -y ca-certificates libterm-readline-gnu-perl systemd-sysv dbus
    dbus-uuidgen > /etc/machine-id
    ln -fs /etc/machine-id /var/lib/dbus/machine-id
    dpkg-divert --local --rename --add /sbin/initctl
    ln -s /bin/true /sbin/initctl
    ui_ok "chroot_prepare done"
}

function pick_shim_blob() {
    local f
    for f in \
        /usr/lib/shim/shimx64.efi.signed \
        /usr/lib/shim/shimx64.efi.signed.previous \
        /usr/lib/shim/shimx64.efi.dualsigned; do
        if [[ -f "$f" ]]; then
            echo "$f"
            return 0
        fi
    done
    return 1
}

function pick_grubx64_blob() {
    local f
    for f in \
        /usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed \
        /usr/lib/grub/x86_64-efi-signed/grubx64.efi; do
        if [[ -f "$f" ]]; then
            echo "$f"
            return 0
        fi
    done
    return 1
}

function install_pkg() {
    ui_heading "Chroot: install_pkg"
    ui_info "kernel install list: ${TARGET_KERNEL_INSTALL_LIST}"

    ui_info "apt-get upgrade (refresh ${TARGET_DEBIAN_SUITE})"
    DEBIAN_FRONTEND=noninteractive apt-get -y upgrade

    ui_info "installing live-boot, bootloader, network, filesystem tools"
    # Note: 'standard' and 'grub-gfxpayload-lists' are intentionally absent.
    # Neither exists as a Debian binary package: 'standard' is a tasksel task
    # name, not an apt-installable package (the closest is 'live-task-standard'
    # for live ISOs); 'grub-gfxpayload-lists' is Ubuntu-only.
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        sudo \
        tasksel \
        live-boot \
        live-boot-initramfs-tools \
        live-config \
        live-config-systemd \
        live-tools \
        live-task-standard \
        discover \
        laptop-detect \
        os-prober \
        network-manager \
        net-tools \
        locales \
        dbus-user-session \
        systemd-resolved \
        grub-common \
        grub-pc \
        grub-pc-bin \
        grub2-common \
        grub-efi-amd64-signed \
        shim-signed \
        mtools \
        binutils \
        gparted \
        parted \
        dosfstools \
        e2fsprogs \
        btrfs-progs \
        xfsprogs \
        ntfs-3g \
        exfatprogs \
        f2fs-tools

    ui_info "installing firmware + CPU microcode (non-free-firmware)"
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        firmware-linux \
        firmware-linux-nonfree \
        firmware-misc-nonfree \
        intel-microcode \
        amd64-microcode || ui_warn "core firmware/microcode batch had non-fatal errors"
    # NIC / Wi-Fi firmware blobs vary by Debian sid availability; tolerate misses.
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        firmware-iwlwifi \
        firmware-realtek \
        firmware-atheros \
        firmware-bnx2 \
        firmware-bnx2x \
        firmware-libertas || ui_warn "some optional NIC firmware packages were unavailable"

    ui_info "installing curated base userspace tools"
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        bash-completion \
        man-db \
        manpages \
        less \
        tree \
        htop \
        lshw \
        inxi \
        pciutils \
        usbutils \
        lsof \
        psmisc \
        smartmontools \
        openssh-client \
        iputils-ping \
        iproute2 \
        dnsutils \
        traceroute \
        rsync \
        zip \
        unzip \
        xz-utils \
        bzip2 \
        p7zip-full \
        nano \
        vim \
        wget \
        curl \
        ca-certificates \
        git \
        acpi \
        acpid \
        squashfs-tools

    ui_info "installing selected kernel(s): ${TARGET_KERNEL_INSTALL_LIST}"
    # shellcheck disable=SC2086
    DEBIAN_FRONTEND=noninteractive apt-get install -y ${TARGET_KERNEL_INSTALL_LIST}

    ui_info "installing Calamares (calamares-settings-debian)"
    DEBIAN_FRONTEND=noninteractive apt-get install -y calamares-settings-debian

    ui_info "verifying /etc/os-release codename before installing the desktop"
    ensure_sid_os_release

    customize_image

    ui_info "apt-get autoremove + locale reconfigure"
    DEBIAN_FRONTEND=noninteractive apt-get autoremove -y
    DEBIAN_FRONTEND=noninteractive dpkg-reconfigure locales || true

    cat <<EOF > /etc/NetworkManager/NetworkManager.conf
[main]
rc-manager=none
plugins=ifupdown,keyfile
dns=systemd-resolved

[ifupdown]
managed=false
EOF
    DEBIAN_FRONTEND=noninteractive dpkg-reconfigure network-manager || true

    if command -v update-initramfs &>/dev/null; then
        ui_info "rebuilding initramfs for installed kernel(s)"
        DEBIAN_FRONTEND=noninteractive update-initramfs -u -k all || update-initramfs -u || true
    fi

    apt-get clean -y
    ui_ok "install_pkg done"
}

function build_image() {
    ui_heading "Chroot: build_image (assemble /image tree)"
    rm -rf /image
    mkdir -p /image/{live,boot/grub,install,EFI/boot,EFI/debian,.disk}

    pushd /image >/dev/null

    local vmlinuz_src initrd_src
    vmlinuz_src="$(ls -1 /boot/vmlinuz-* 2>/dev/null | sort -V | tail -1)"
    initrd_src="$(ls -1 /boot/initrd.img-* 2>/dev/null | sort -V | tail -1)"
    if [[ -z "${vmlinuz_src:-}" || ! -f "$vmlinuz_src" ]]; then
        echo "No kernel vmlinuz under /boot." >&2
        exit 1
    fi
    if [[ -z "${initrd_src:-}" || ! -f "$initrd_src" ]]; then
        echo "No initrd under /boot." >&2
        exit 1
    fi

    cp "$vmlinuz_src" live/vmlinuz
    cp "$initrd_src" live/initrd.img

    wget --progress=dot https://memtest.org/download/v7.00/mt86plus_7.00.binaries.zip -O install/memtest86.zip || true
    if [[ -f install/memtest86.zip ]]; then
        unzip -p install/memtest86.zip memtest64.bin > install/memtest86+.bin 2>/dev/null || true
        unzip -p install/memtest86.zip memtest64.efi > install/memtest86+.efi 2>/dev/null || true
        rm -f install/memtest86.zip
    fi

    echo "SidneyDeb live session (Debian ${TARGET_DEBIAN_SUITE})" > .disk/info
    printf '%s\n' "${TARGET_DEBIAN_SUITE}" > .disk/suite || true

    touch sidneydeb
    cat <<EOF > boot/grub/grub.cfg
search --set=root --file /sidneydeb

insmod all_video

set default="0"
set timeout=30

menuentry "$GRUB_LIVEBOOT_LABEL" {
    linux /live/vmlinuz boot=live components quiet splash ---
    initrd /live/initrd.img
}

menuentry "Live session (nomodeset)" {
    linux /live/vmlinuz boot=live components nomodeset noeject ---
    initrd /live/initrd.img
}

grub_platform
if [ "\$grub_platform" = "efi" ]; then
menuentry "UEFI firmware settings" {
    fwsetup
}
menuentry "Test memory with Memtest86+ (UEFI)" {
    linux /install/memtest86+.efi
}
else
menuentry "Test memory with Memtest86+ (BIOS)" {
    linux16 /install/memtest86+.bin
}
fi
EOF

    dpkg-query -W --showformat='${Package} ${Version}\n' | tee live/filesystem.manifest >/dev/null
    cp -v live/filesystem.manifest live/filesystem.manifest-desktop

    local pkg
    for pkg in $TARGET_PACKAGE_REMOVE; do
        sed -i "/$pkg/d" live/filesystem.manifest-desktop
    done

    cat <<EOF > README.diskdefines
#define DISKNAME  ${GRUB_LIVEBOOT_LABEL}
#define TYPE  binary
#define TYPEbinary  1
#define ARCH  amd64
#define ARCHamd64  1
#define DISKNUM  1
#define DISKNUM1  1
#define TOTALNUM  0
#define TOTALNUM0  1
EOF

    local shim_src grubx_src
    shim_src="$(pick_shim_blob)"
    grubx_src="$(pick_grubx64_blob)"
    [[ -z "$shim_src" ]] && { echo "shim-signed blob not found" >&2; exit 1; }
    [[ -z "$grubx_src" ]] && { echo "grub EFI blob not found" >&2; exit 1; }
    cp "$shim_src" EFI/boot/bootx64.efi
    if [[ -f /usr/lib/shim/mmx64.efi ]]; then
        cp /usr/lib/shim/mmx64.efi EFI/boot/mmx64.efi
    fi
    cp "$grubx_src" EFI/boot/grubx64.efi
    cp boot/grub/grub.cfg EFI/debian/grub.cfg

    (
        cd boot/grub
        dd if=/dev/zero of=efiboot.img bs=1M count=10 status=none
        mkfs.vfat -F 16 efiboot.img
        LC_CTYPE=C mmd -i efiboot.img efi efi/debian efi/boot
        LC_CTYPE=C mcopy -i efiboot.img ../../EFI/boot/bootx64.efi ::efi/boot/bootx64.efi
        LC_CTYPE=C mcopy -i efiboot.img ../../EFI/boot/mmx64.efi ::efi/boot/mmx64.efi 2>/dev/null || true
        LC_CTYPE=C mcopy -i efiboot.img ../../EFI/boot/grubx64.efi ::efi/boot/grubx64.efi
        LC_CTYPE=C mcopy -i efiboot.img ./grub.cfg ::efi/debian/grub.cfg
    )

    grub-mkstandalone \
      --format=i386-pc \
      --output=boot/grub/core.img \
      --install-modules="linux16 linux normal iso9660 biosdisk memdisk search tar ls" \
      --modules="linux16 linux normal iso9660 biosdisk search" \
      --locales="" \
      --fonts="" \
      "boot/grub/grub.cfg=boot/grub/grub.cfg"

    cat /usr/lib/grub/i386-pc/cdboot.img boot/grub/core.img > boot/grub/bios.img

    /bin/bash -c "(find . -type f -print0 | xargs -0 md5sum | grep -v -e 'boot/grub/efiboot.img' -e 'boot/grub/bios.img' > md5sum.txt)"

    popd >/dev/null
    ui_ok "build_image done"
}

function finish_up() {
    ui_heading "Chroot: finish_up"
    truncate -s 0 /etc/machine-id
    rm /sbin/initctl
    dpkg-divert --rename --remove /sbin/initctl || true
    rm -rf /tmp/*
    rm -f ~/.bash_history
    ui_ok "chroot cleaned for squashfs capture"
}

function chroot_main() {
    shift
    set_defaults
    set_installer_and_manifest_defaults

    export TARGET_DEBIAN_SUITE="${TARGET_DEBIAN_SUITE:-sid}"
    export TARGET_DEBIAN_MIRROR="${TARGET_DEBIAN_MIRROR:?}"
    export TARGET_DEBIAN_COMPONENTS="${TARGET_DEBIAN_COMPONENTS:-main contrib non-free non-free-firmware}"

    normalize_desktop_variant
    export TARGET_DESKTOP="${TARGET_DESKTOP:-gnome}"

    [[ -z "${TARGET_NAME:-}" ]] && export TARGET_NAME
    TARGET_NAME="${TARGET_NAME:-$(default_target_name)}"

    check_settings

    [[ -z "${TARGET_KERNEL_PROFILE:-}${TARGET_KERNEL_PACKAGE:-}" ]] && TARGET_KERNEL_PROFILE="generic"
    export TARGET_KERNEL_PROFILE TARGET_KERNEL_PACKAGE
    set_target_kernel_install_list

    check_chroot_root

    if [[ $# == 0 || $# > 3 ]]; then
        echo "Syntax: $0 --chroot-internal [start_cmd] [-] [end_cmd]"
        exit 1
    fi

    local dash_flag=false start_index=0 end_index=${#CHROOT_CMD[*]} ii index
    for ii in "$@"; do
        if [[ $ii == "-" ]]; then dash_flag=true; continue; fi
        chroot_find_index "$ii"
        if [[ $dash_flag == false ]]; then start_index=$index; else end_index=$((index + 1)); fi
    done
    [[ $dash_flag == false ]] && end_index=$((start_index + 1))

    local i
    for ((i=start_index; i<end_index; i++)); do
        "${CHROOT_CMD[i]}"
    done
    echo "$0 --chroot-internal - done."
}

function chroot_help() {
    echo "Chroot internal — use via run_chroot."
    exit 1
}

function chroot_find_index() {
    local i
    for ((i=0; i<${#CHROOT_CMD[*]}; i++)); do
        if [ "${CHROOT_CMD[i]}" == "$1" ]; then
            index=$i
            return
        fi
    done
    echo "Unknown chroot cmd: $1"
    exit 1
}

function check_chroot_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "Chroot phase must run as root."
        exit 1
    fi
    export HOME=/root
    export LC_ALL=C
}

if [[ "${1:-}" == "--chroot-internal" ]]; then
    chroot_main "$@"
else
    host_main "$@"
fi
