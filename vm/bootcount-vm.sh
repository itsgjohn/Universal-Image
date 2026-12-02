#!/bin/sh
# Test-only helper for vm/test-bootcount.py, run inside the VM as root.
#
#   bootcount-vm.sh make <id> <build id> [broken]
#       Snapshot the running deployment as deploy/<id> (a stand-in for a new
#       update), mark it with <build id>, optionally break its init so the
#       boot ends in a kernel panic, then commit it the way void-update does:
#       grub.cfg default, current, and a boot-counting trial falling back to
#       the deployment that was current.
#   bootcount-vm.sh state
#       Print one line: trial, tries, good, current and the grub.cfg default.
set -eu
# shellcheck source=../system_files/usr/lib/void/common.sh source-path=SCRIPTDIR
. /usr/lib/void/common.sh

WORK=$(mktemp -d /tmp/bootcount.XXXXXX)
cleanup() {
    rc=$?
    close_system || true
    remove_work "$WORK" || true
    exit "$rc"
}
trap cleanup 0
open_system "$WORK"

case ${1:-} in
    make)
        id=$2
        booted=$(booted_deployment)
        good=$(read_current "$TOP")
        new=$TOP/$DEPLOY_PARENT/$id
        btrfs subvolume snapshot "$TOP/$DEPLOY_PARENT/$booted" "$new" >/dev/null
        btrfs property set "$new" ro false >/dev/null 2>&1 || true
        printf '%s\n' "$3" > "$new/usr/share/void/build-id"
        if [ "${4:-}" = broken ]; then
            # PID 1 exits at once: the kernel panics, panic=10 reboots. It
            # prints nothing, which would cut into the kernel's panic line.
            rm -f "$new/usr/bin/init"
            printf '#!/bin/sh\nexit 1\n' > "$new/usr/bin/init"
            chmod 0755 "$new/usr/bin/init"
        fi
        btrfs property set "$new" ro true
        /usr/bin/void-grub --root "$TOP" --uuid "$ROOT_UUID" --id "$id" \
            --write "$ESP/grub/grub.cfg"
        write_current "$TOP" "$id"
        trial_start "$ESP" "$id" "$good"
        sync
        echo "made $id (${4:-good}), fallback $good"
        ;;
    state)
        default=$(sed -n 's/^set default=//p' "$ESP/grub/grub.cfg")
        printf 'STATE trial=%s tries=%s good=%s current=%s default=%s\n' \
            "$(bootenv_get "$ESP" void_trial)" "$(bootenv_get "$ESP" void_tries)" \
            "$(bootenv_get "$ESP" void_good)" "$(read_current "$TOP")" "$default"
        ;;
    *)
        echo "usage: bootcount-vm.sh make <id> <build id> [broken] | state" >&2
        exit 2
        ;;
esac
