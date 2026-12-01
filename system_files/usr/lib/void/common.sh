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

# Filesystem labels.
ROOT_LABEL=${ROOT_LABEL:-voidroot}
ESP_LABEL=${ESP_LABEL:-ESP}

# GPT partition type codes, as sgdisk spells them.
TYPE_ESP=${TYPE_ESP:-ef00}
TYPE_LINUX=${TYPE_LINUX:-8300}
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

# current_deployment: the ID recorded in the state file on @var. Without a
# state file, fall back to the subvolume this system was booted from.
# Prints nothing and fails if neither is known.
current_deployment() {
    _id=
    if [ -r /var/lib/void/current ]; then
        _id=$(cat /var/lib/void/current)
    fi
    if [ -z "$_id" ] && [ -r /proc/cmdline ]; then
        _id=$(tr ' ' '\n' < /proc/cmdline |
            sed -n "s#^rootflags=.*subvol=/\{0,1\}$DEPLOY_PARENT/\([^,]*\).*#\1#p" |
            tail -n 1)
    fi
    [ -n "$_id" ] || return 1
    printf '%s\n' "$_id"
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

# ---------------------------------------------------------------------------
# Disks
# ---------------------------------------------------------------------------

# list_disks: the device path of every whole disk, one per line.
list_disks() {
    lsblk -dn -o NAME,TYPE |
        awk '$2 == "disk" && $1 !~ /^(zram|ram)/ { print "/dev/" $1 }'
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
