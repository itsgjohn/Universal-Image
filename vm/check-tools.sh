#!/bin/sh
# Test-only: runs inside the VM as root and checks the shipped void tools.
# build-rootfs.sh adds it to the test rootfs; the image does not contain it.
# Needs no network. Ends with "TOOLS RESULT: pass" or "TOOLS RESULT: fail".

failed=0

# check <name> <command>...: run the command and report pass or FAIL.
check() {
    name=$1
    shift
    if "$@" > /tmp/check.log 2>&1; then
        echo "pass: $name"
    else
        echo "FAIL: $name"
        tail -n 8 /tmp/check.log
        failed=1
    fi
}

ls -l /usr/bin/void-* /usr/lib/void/* /usr/share/void/firmware-keep

for tool in update rollback grub prune prune-firmware; do
    check "void-$tool is executable" test -x "/usr/bin/void-$tool"
done
check "firmware-keep present" test -s /usr/share/void/firmware-keep

for tool in update rollback grub prune; do
    check "void-$tool -h" "void-$tool" -h
    head -n 1 /tmp/check.log
done

# The inner script is single-quoted so the child shell expands it.
# shellcheck disable=SC2016
check "common.sh helpers" sh -euc '
. /usr/lib/void/common.sh
require_cmds tar btrfs blkid findmnt date mount umount lsblk awk sed sort podman mktemp reboot
echo "current: $(current_deployment)"
echo "new id: $(deployment_id)"
disk=$(list_disks | head -n 1)
[ -n "$disk" ]
echo "disk: $disk $(disk_info "$disk")"
'
cat /tmp/check.log

# The disk helpers on the real disk: root partition (not "dev[/deploy/id]"),
# ESP by label on the same disk, UUID from the filesystem.
# shellcheck disable=SC2016
check "root, ESP and UUID found" sh -euc '
. /usr/lib/void/common.sh
dev=$(root_device)
esp=$(esp_device "$dev")
uuid=$(fs_uuid "$dev")
echo "root=$dev esp=$esp uuid=$uuid"
[ "$uuid" = "$(findmnt -no UUID /)" ]
[ "$esp" = "$(findmnt -no SOURCE /boot/efi)" ]
'
cat /tmp/check.log
check "void-rollback -l" void-rollback -l
cat /tmp/check.log

check "void-prune --dry-run" void-prune --dry-run
cat /tmp/check.log

# void-grub on the real Btrfs top level, reading the UUID by itself, must
# give the same config the disk booted from.
top=/var/tmp/grub-top
mkdir -p "$top"
if mount -t btrfs -o subvolid=5 "$(findmnt -nvo SOURCE /)" "$top"; then
    check "void-grub on the real disk" void-grub --root "$top" --write /tmp/grub.cfg
    check "void-grub output = booted grub.cfg" cmp /tmp/grub.cfg /boot/efi/grub/grub.cfg
    umount "$top"
else
    check "mount the Btrfs top level" false
fi
rmdir "$top"
rm -f /tmp/grub.cfg

# void-prune-firmware on a copy, with no VOID_FIRMWARE_KEEP set, so it has to
# find the shipped keep list by itself.
copy=/var/tmp/prune-test
rm -rf "$copy"
mkdir -p "$copy/usr/lib"
cp -a /usr/lib/firmware "$copy/usr/lib/"
check "void-prune-firmware on a copy" void-prune-firmware "$copy"
cat /tmp/check.log
check "kept amd-ucode" test -d "$copy/usr/lib/firmware/amd-ucode"
rm -rf "$copy"

# oci-fetch.sh against a tiny image made here (no network).
work=/var/tmp/oci-test
rm -rf "$work" /tmp/oci-cache
mkdir -p "$work/src/etc" "$work/src/bin"
echo marker > "$work/src/etc/marker"
cp /usr/bin/true "$work/src/bin/true"
caps=no
if command -v setcap >/dev/null 2>&1; then
    setcap cap_net_raw+ep "$work/src/bin/true" && caps=yes
fi

seed() {
    podman --root "$work/store" --runroot /tmp/oci-seed "$@"
}
make_archive() {
    tar --xattrs --xattrs-include='*' -C "$work/src" -cf "$work/src.tar" . &&
        seed import "$work/src.tar" localhost/seed &&
        seed save --format oci-archive -o "$work/image.tar" localhost/seed
}
check "make test image" make_archive
check "oci-fetch.sh" sh /usr/lib/void/oci-fetch.sh \
    "oci-archive:$work/image.tar" "$work/out" /tmp/oci-cache
check "unpacked file" grep -qx marker "$work/out/etc/marker"
if [ "$caps" = yes ]; then
    check "file capability kept" sh -c \
        "getcap '$work/out/bin/true' | grep -q cap_net_raw"
else
    echo "skip: file capability (no setcap)"
fi
left=$(ls -A /var/lib/void/oci)
check "oci-fetch.sh removed its storage" test -z "$left"
check "oci-fetch.sh removed its run state" test ! -e /tmp/oci-cache/run
check "no leftover mounts" sh -c '! grep -qE "void/oci|oci-cache" /proc/mounts'

umount "$work/store/overlay" 2>/dev/null
rm -rf "$work" /tmp/oci-seed /tmp/oci-cache /tmp/check.log

if [ "$failed" -eq 0 ]; then
    echo "TOOLS RESULT: pass"
else
    echo "TOOLS RESULT: fail"
fi
