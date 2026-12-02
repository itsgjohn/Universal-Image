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

for tool in update rollback grub prune prune-firmware localize boot-ok; do
    check "void-$tool is executable" test -x "/usr/bin/void-$tool"
done
check "firmware-keep present" test -s /usr/share/void/firmware-keep
# shellcheck disable=SC2016
check "resolv.conf points at NetworkManager" sh -c \
    '[ "$(readlink /etc/resolv.conf)" = /run/NetworkManager/resolv.conf ]'

for tool in update rollback grub prune boot-ok; do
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

# void-prune-firmware on a copy of the running system's firmware. The copy
# borrows the real map and modules (symlinks), the real /sys and /proc are
# probed, and state goes to a scratch dir so the live @var is untouched.
copy=/var/tmp/prune-test
state=/var/tmp/prune-state
rm -rf "$copy" "$state"
mkdir -p "$copy/usr/lib" "$copy/usr/share" "$state"
cp -a /usr/lib/firmware "$copy/usr/lib/"
ln -s /usr/lib/modules "$copy/usr/lib/modules"
ln -s /usr/share/void "$copy/usr/share/void"
fw=$copy/usr/lib/firmware
before=$(du -sk "$fw" | cut -f1)
check "firmware map shipped" test -s /usr/share/void/firmware-map
check "void-prune-firmware on a copy" void-prune-firmware --state-root "$state" "$copy"
cat /tmp/check.log
after=$(du -sk "$fw" | cut -f1)
echo "FIRMWARE SIZE: before=${before}K after=${after}K"
check "firmware was pruned" test "$after" -lt "$before"
vendor=$(sed -n 's/^vendor_id[[:space:]]*:[[:space:]]*//p' /proc/cpuinfo | head -n 1)
echo "cpu vendor: $vendor"
case $vendor in
    AuthenticAMD)
        check "kept amd-ucode" test -d "$fw/amd-ucode"
        check "removed intel-ucode" test ! -e "$fw/intel-ucode" ;;
    GenuineIntel)
        # The image ships no intel-ucode (Void keeps it in a nonfree package),
        # so only the removal of the other vendor's microcode is testable.
        [ ! -d /usr/lib/firmware/intel-ucode ] || check "kept intel-ucode" test -d "$fw/intel-ucode"
        check "removed amd-ucode" test ! -e "$fw/amd-ucode" ;;
esac
check "kept USB-claimed firmware (rtl_bt)" test -d "$fw/rtl_bt"
check "state written to the state root" test -f "$state/var/lib/void/firmware-hw"
check "log written to the state root" test -s "$state/var/log/firmware-prune.log"
check "copy has no var of its own" test ! -e "$copy/var"
tail -n 2 "$state/var/log/firmware-prune.log"
rm -rf "$copy" "$state"

# zram swap: the service ran at boot; check the device, the algorithm, the
# size (RAM/2 capped at 8 GiB, unless /var/lib/void/zram.conf overrides it)
# and the sysctl values. Running the setup again must change nothing.
check "zram service enabled" test -e /etc/runit/runsvdir/default/zram
check "zram0 is active swap" grep -q '^/dev/zram0 ' /proc/swaps
check "zram swap priority 100" sh -c "awk '\$1==\"/dev/zram0\"{exit !(\$5==100)}' /proc/swaps"
check "zram algorithm is zstd" grep -q '\[zstd\]' /sys/block/zram0/comp_algorithm
want_mib=$(ZRAM_CONF=/var/lib/void/zram.conf sh -c '. /usr/lib/void/zram.sh; zram_size_mib')
got_bytes=$(cat /sys/block/zram0/disksize 2>/dev/null || echo 0)
echo "zram size: want ${want_mib} MiB, got $((got_bytes / 1048576)) MiB"
check "zram size = RAM/2 (cap 8 GiB)" test "$got_bytes" -eq $((want_mib * 1048576))
check "vm.swappiness = 180" test "$(sysctl -n vm.swappiness)" = 180
check "vm.page-cluster = 0" test "$(sysctl -n vm.page-cluster)" = 0
check "zram setup is repeatable" sh -c '. /usr/lib/void/zram.sh; zram_setup'
check "still one zram swap" test "$(grep -c '^/dev/zram' /proc/swaps)" = 1
check "service log reports success" sh -c "sv status zram | grep -q '^run:'"
tail -n 1 /tmp/check.log

# Boot counting: panic=10 on the command line, the service ran this boot and,
# with no trial on this disk, found nothing to do.
check "panic=10 on the kernel command line" grep -qw 'panic=10' /proc/cmdline
check "void-boot-ok service enabled" test -e /etc/runit/runsvdir/default/void-boot-ok
check "void-boot-ok service is up" sh -c "sv status void-boot-ok | grep -q '^run:'"
check "void-boot-ok found no trial" sh -c "tail -n 3 /var/log/void-boot-ok.log | grep -q 'no boot-counting trial'"
tail -n 2 /var/log/void-boot-ok.log
check "booted grub.cfg has the boot-counting header" grep -qF 'save_env -f' /boot/efi/grub/grub.cfg

# Automount: the tools it needs are in the image and the session started it
# (hot-plug itself is tested by vm/test-automount.py).
check "void-automount is executable" test -x /usr/bin/void-automount
check "udisksctl, gio and notify-send exist" sh -c 'command -v udisksctl && command -v gio && command -v notify-send'
check "void-automount runs in the session" pgrep -f '/bin/sh /usr/bin/void-automount'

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
