# shellcheck shell=sh
# Shared settings and helpers for the void-* tools. Source it, do not run it:
#   . /usr/lib/void/common.sh
#
# The Installer reuses this file, so keep the names stable.

# ---------------------------------------------------------------------------
# Settings. Each one can be overridden from the environment.
# ---------------------------------------------------------------------------

# shellcheck disable=SC2034  # used by the scripts that source this file
{
IMAGE_REPO=${IMAGE_REPO:-ghcr.io/itsgjohn/universal-image}
IMAGE_TAG=${IMAGE_TAG:-latest}

# Deployments live in <btrfs top level>/$DEPLOY_PARENT/<id>.
DEPLOY_PARENT=${DEPLOY_PARENT:-deploy}

# How many deployments pruning keeps: the default, the running one, then the
# newest others until this many are kept (3 = the default and two updates
# back). The default and the running one are kept even if this is lower.
KEEP_DEPLOYMENTS=${KEEP_DEPLOYMENTS:-3}

# Filesystem labels.
ROOT_LABEL=${ROOT_LABEL:-voidroot}
ESP_LABEL=${ESP_LABEL:-ESP}

# GPT partition type codes, as sgdisk spells them.
TYPE_ESP=${TYPE_ESP:-ef00}
TYPE_LINUX=${TYPE_LINUX:-8300}

# Persistent state on the @var subvolume, relative to the Btrfs top level.
STATE_DIR=${STATE_DIR:-@var/lib/void}

# Extra kernel arguments for every GRUB entry. A machine replaces them with
# one line in $STATE_DIR/kernel-args (for example a serial console).
KERNEL_ARGS=${KERNEL_ARGS:-quiet}

# For the Installer and for tests only. When set, the tools use these
# instead of finding and mounting the real ones:
#   VOID_TOP        an already mounted Btrfs top level (holds deploy/, @var)
#   VOID_ESP        an already mounted ESP
#   VOID_ROOT_UUID  the Btrfs UUID written into root=
}

# ---------------------------------------------------------------------------
# Messages
# ---------------------------------------------------------------------------

log() { printf '==> %s\n' "$*"; }

warn() { printf 'warning: %s\n' "$*" >&2; }

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

# ---------------------------------------------------------------------------
# Preconditions
# ---------------------------------------------------------------------------

need_root() {
    [ "$(id -u)" -eq 0 ] || die "must run as root"
}

# require_cmds <command>...: stop if any of them is not installed.
require_cmds() {
    _missing=
    for _cmd in "$@"; do
        command -v "$_cmd" >/dev/null 2>&1 || _missing="$_missing $_cmd"
    done
    [ -z "$_missing" ] || die "missing commands:$_missing"
}

# confirm <question>: succeed only on an explicit yes. No input means no.
confirm() {
    printf '%s [y/N] ' "$1"
    _answer=
    read -r _answer || true
    case $_answer in
        [yY]|[yY][eE][sS]) return 0 ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# Deployments
# ---------------------------------------------------------------------------

# deployment_id: the ID for a deployment made now (UTC date, YYYYMMDD).
deployment_id() {
    date -u +%Y%m%d
}

# booted_deployment: the deployment this system was booted from, read from
# rootflags=subvol=deploy/<id> on the kernel command line.
booted_deployment() {
    [ -r /proc/cmdline ] || return 1
    _id=$(tr ' ' '\n' < /proc/cmdline |
        sed -n "s#^rootflags=.*subvol=/\{0,1\}$DEPLOY_PARENT/\([^,]*\).*#\1#p" |
        tail -n 1)
    [ -n "$_id" ] || return 1
    printf '%s\n' "$_id"
}

# current_deployment: the ID recorded in the state file on @var, which is the
# one GRUB boots by default. Without a state file, fall back to the booted
# deployment. Prints nothing and fails if neither is known.
current_deployment() {
    _id=
    if [ -r /var/lib/void/current ]; then
        _id=$(cat /var/lib/void/current)
    fi
    if [ -z "$_id" ]; then
        _id=$(booted_deployment) || return 1
    fi
    printf '%s\n' "$_id"
}

# read_current <top>: the default deployment recorded under <top>.
read_current() {
    [ -r "$1/$STATE_DIR/current" ] || return 1
    _id=$(cat "$1/$STATE_DIR/current")
    [ -n "$_id" ] || return 1
    printf '%s\n' "$_id"
}

# write_current <top> <id>: record <id> as the default deployment. Written
# to a new file and renamed, so a crash leaves the old or the new ID.
write_current() {
    mkdir -p "$1/$STATE_DIR"
    printf '%s\n' "$2" > "$1/$STATE_DIR/current.new"
    mv -f "$1/$STATE_DIR/current.new" "$1/$STATE_DIR/current"
}

# list_deployments_in <top>: one ID per line under <top>/$DEPLOY_PARENT,
# newest first. Prints nothing if there are none.
list_deployments_in() {
    for _dir in "$1/$DEPLOY_PARENT"/*/; do
        [ -d "$_dir" ] || continue
        _dir=${_dir%/}
        printf '%s\n' "${_dir##*/}"
    done | sort -r
}

# deployment_kernels <deployment dir>: every kernel version in its /boot
# that also has a matching initramfs, oldest first.
deployment_kernels() {
    for _k in "$1"/boot/vmlinuz-*; do
        [ -f "$_k" ] || continue
        _v=${_k##*/vmlinuz-}
        [ -f "$1/boot/initramfs-$_v.img" ] || continue
        printf '%s\n' "$_v"
    done | sort -V
}

# deployment_kernel <deployment dir>: the newest bootable kernel version.
# Fails if there is none.
deployment_kernel() {
    _v=$(deployment_kernels "$1" | tail -n 1)
    [ -n "$_v" ] || return 1
    printf '%s\n' "$_v"
}

# ---------------------------------------------------------------------------
# Deleting old deployments
# ---------------------------------------------------------------------------

# prune_list <top>: the IDs pruning would delete, one per line, newest first.
# The default and the running deployment are never listed. Fails without
# listing anything if KEEP_DEPLOYMENTS is not a number or the default is
# unknown or missing, because then nothing is safe to delete.
prune_list() {
    case $KEEP_DEPLOYMENTS in
        ''|*[!0-9]*)
            warn "KEEP_DEPLOYMENTS is not a number: $KEEP_DEPLOYMENTS"
            return 1 ;;
    esac
    _default=$(read_current "$1") || {
        warn "no default deployment recorded"
        return 1
    }
    [ -d "$1/$DEPLOY_PARENT/$_default" ] || {
        warn "default deployment missing: $DEPLOY_PARENT/$_default"
        return 1
    }
    _running=$(booted_deployment) || _running=
    _all=$(list_deployments_in "$1")

    # Count the protected ones first: an older default or running deployment
    # takes one of the places even though it sorts after newer ones.
    _kept=0
    for _d in $_all; do
        if [ "$_d" = "$_default" ] || [ "$_d" = "$_running" ]; then
            _kept=$((_kept + 1))
        fi
    done
    for _d in $_all; do
        if [ "$_d" = "$_default" ] || [ "$_d" = "$_running" ]; then
            continue
        fi
        if [ "$_kept" -lt "$KEEP_DEPLOYMENTS" ]; then
            _kept=$((_kept + 1))
        else
            printf '%s\n' "$_d"
        fi
    done
}

# delete_deployment <top> <id>: delete the subvolume deploy/<id>. It does not
# check whether the deployment is in use; callers must (see prune_list).
delete_deployment() {
    case $2 in
        ''|.|..|*/*) warn "invalid deployment ID: $2"; return 1 ;;
    esac
    _path=$1/$DEPLOY_PARENT/$2
    btrfs property set "$_path" ro false >/dev/null 2>&1 || true
    btrfs subvolume delete "$_path" >/dev/null || {
        warn "could not delete $DEPLOY_PARENT/$2"
        return 1
    }
}

# prune_deployments <top> [id]...: delete the given deployments, or without
# IDs everything prune_list names. Tries every one; fails if any could not be
# deleted. grub.cfg still lists deleted ones until refresh_grub runs.
prune_deployments() {
    _top=$1
    shift
    if [ $# -eq 0 ]; then
        _list=$(prune_list "$_top") || return 1
        # shellcheck disable=SC2086  # one ID per word
        set -- $_list
    fi
    _rc=0
    for _old in "$@"; do
        log "deleting deployment $_old"
        delete_deployment "$_top" "$_old" || _rc=1
    done
    return "$_rc"
}

# refresh_grub <void-grub> <top> <uuid> <default id> <grub.cfg> <backup>:
# write grub.cfg again for the same default. If that fails, put back the copy
# saved in <backup> and fail.
refresh_grub() {
    cp "$5" "$6" || return 1
    if ! "$1" --root "$2" --uuid "$3" --id "$4" --write "$5"; then
        cp "$6" "$5" || warn "could not restore $5"
        return 1
    fi
}

# ---------------------------------------------------------------------------
# Disks
# ---------------------------------------------------------------------------

# list_disks: the device path of every whole disk, one per line.
list_disks() {
    lsblk -dn -o NAME,TYPE |
        awk '$2 == "disk" && $1 !~ /^(zram|ram)/ { print "/dev/" $1 }'
}

# mount_source <dir>: the block device mounted at or above <dir>. For a
# Btrfs subvolume findmnt prints "/dev/sda2[/deploy/<id>]"; -v asks for the
# plain device, and any "[...]" left over is cut off as well.
mount_source() {
    _dev=$(findmnt -n -v -o SOURCE --target "$1" 2>/dev/null | head -n 1)
    _dev=${_dev%%\[*}
    [ -b "$_dev" ] || return 1
    printf '%s\n' "$_dev"
}

# root_device: the Btrfs partition this system runs from. Falls back to the
# partition labelled $ROOT_LABEL.
root_device() {
    _dev=$(mount_source /) || _dev=
    if [ -z "$_dev" ]; then
        _dev=$(blkid -l -o device -t "LABEL=$ROOT_LABEL" 2>/dev/null) || _dev=
    fi
    [ -b "$_dev" ] || return 1
    printf '%s\n' "$_dev"
}

# fs_uuid <device>: the filesystem UUID of <device>.
fs_uuid() {
    _uuid=$(blkid -s UUID -o value "$1" 2>/dev/null) || return 1
    [ -n "$_uuid" ] || return 1
    printf '%s\n' "$_uuid"
}

# esp_device <root device>: the partition labelled $ESP_LABEL on the same
# disk as <root device>. Never picks an ESP on another disk, so an update
# cannot write to a USB stick or a second system's ESP.
esp_device() {
    _disk=$(lsblk -n -o PKNAME "$1" 2>/dev/null | head -n 1)
    [ -n "$_disk" ] || return 1
    for _dev in $(blkid -o device -t "LABEL=$ESP_LABEL" 2>/dev/null); do
        if [ "$(lsblk -n -o PKNAME "$_dev" 2>/dev/null | head -n 1)" = "$_disk" ]; then
            printf '%s\n' "$_dev"
            return 0
        fi
    done
    return 1
}

# mount_top <device> <dir>: mount the Btrfs top level (subvolume ID 5), which
# holds deploy/, @var and @home.
mount_top() {
    mkdir -p "$2"
    mount -t btrfs -o subvolid=5,compress=zstd,noatime "$1" "$2"
}

# mount_esp <device> <dir>
mount_esp() {
    mkdir -p "$2"
    mount -t vfat -o umask=0077,noatime "$1" "$2"
}

# open_system <work dir> [noesp]: set TOP (Btrfs top level) and, unless
# "noesp" is given, ESP (mounted ESP) and ROOT_UUID. Mounts what VOID_TOP and
# VOID_ESP do not already name under <work dir>. close_system undoes it.
_MOUNTED_TOP=
_MOUNTED_ESP=
# shellcheck disable=SC2034  # TOP, ESP and ROOT_UUID are for the caller
open_system() {
    TOP=${VOID_TOP:-}
    ESP=${VOID_ESP:-}
    if [ -n "$TOP" ]; then
        ROOT_DEV=$(mount_source "$TOP") || ROOT_DEV=
    else
        ROOT_DEV=$(root_device) || die "could not find the root Btrfs partition"
        mount_top "$ROOT_DEV" "$1/top" || die "could not mount the Btrfs top level"
        _MOUNTED_TOP=$1/top
        TOP=$1/top
    fi
    [ "${2:-}" != noesp ] || return 0

    ROOT_UUID=${VOID_ROOT_UUID:-}
    if [ -z "$ROOT_UUID" ]; then
        [ -n "$ROOT_DEV" ] || die "could not find the root Btrfs partition"
        ROOT_UUID=$(fs_uuid "$ROOT_DEV") || die "could not read the UUID of $ROOT_DEV"
    fi
    if [ -z "$ESP" ]; then
        [ -n "$ROOT_DEV" ] || die "could not find the root Btrfs partition"
        _esp=$(esp_device "$ROOT_DEV") ||
            die "no partition labelled $ESP_LABEL on the disk of $ROOT_DEV"
        mount_esp "$_esp" "$1/esp" || die "could not mount the ESP ($_esp)"
        _MOUNTED_ESP=$1/esp
        ESP=$1/esp
    fi
}

# close_system: unmount what open_system mounted. Fails if anything stays
# mounted.
close_system() {
    if [ -n "$_MOUNTED_ESP" ] && umount "$_MOUNTED_ESP"; then
        _MOUNTED_ESP=
    fi
    if [ -n "$_MOUNTED_TOP" ] && umount "$_MOUNTED_TOP"; then
        _MOUNTED_TOP=
    fi
    [ -z "$_MOUNTED_ESP$_MOUNTED_TOP" ]
}

# remove_work <dir>: delete a work directory, but never while something is
# still mounted inside it (rm -rf would then wipe the mounted filesystem).
remove_work() {
    if grep -qF " $1/" /proc/mounts; then
        warn "still mounted under $1; left it in place"
        return 1
    fi
    rm -rf "$1"
}

# disk_info <device>: "<model> <size>" on one line. Spaces in the model name
# become underscores, so callers can split the line into exactly two words.
disk_info() {
    _model=$(lsblk -dn -o MODEL "$1" |
        sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' |
        tr ' ' '_')
    _size=$(lsblk -dn -o SIZE "$1" | tr -d ' ')
    printf '%s %s\n' "${_model:-unknown}" "${_size:-unknown}"
}
