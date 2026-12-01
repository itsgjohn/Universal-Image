#!/bin/sh
# Test-only unit test for void-grub and void-rollback, run in the container
# as root. No VM, no Btrfs: it builds fake deployment trees in a scratch
# directory and points the tools at it with VOID_TOP, VOID_ESP and
# VOID_ROOT_UUID. Ends with "GRUB TEST: pass" or "GRUB TEST: fail".
#
# Fake deployments (newest first):
#   20261201  kernels 6.12.5_1 and 6.12.10_1 (a plain text sort would wrongly
#             pick 6.12.5_1)
#   20260601  a kernel without an initramfs: not bootable, must be skipped
#   20260101  kernel 6.1.0_1
#
# The tools run under dash when it is installed, as on Void, where /bin/sh is
# dash (on Fedora /bin/sh is bash, which would hide bashisms).
#
# "ok" only echoes and cannot fail, so "A && ok || bad" is a safe if/else.
# shellcheck disable=SC2015
set -u

repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
sh='sh'
command -v dash >/dev/null 2>&1 && sh=dash
bin=$repo/system_files/usr/bin
echo "shell for the tools: $sh"
t=$(mktemp -d /tmp/test-grub.XXXXXX)
uuid=11111111-2222-3333-4444-555555555555
failed=0

ok() { echo "pass: $1"; }
bad() { echo "FAIL: $1"; failed=1; }

# expect <name> <file> <fixed string>: the file contains the line.
expect() {
    if grep -qxF -- "$3" "$2"; then ok "$1"; else bad "$1"; echo "  wanted: $3"; fi
}
# reject <name> <file> <fixed string>: no line contains the string.
reject() {
    if grep -qF -- "$3" "$2"; then bad "$1"; else ok "$1"; fi
}
# syntax <file>: GRUB's own parser accepts it (skipped if not installed).
syntax() {
    if command -v grub2-script-check >/dev/null 2>&1; then
        if grub2-script-check "$1"; then ok "grub2-script-check $2"; else bad "grub2-script-check $2"; fi
    fi
}

kernel() {
    mkdir -p "$t/top/deploy/$1/boot"
    : > "$t/top/deploy/$1/boot/vmlinuz-$2"
    [ "${3:-}" = noinitrd ] || : > "$t/top/deploy/$1/boot/initramfs-$2.img"
}
kernel 20260101 6.1.0_1
kernel 20260601 6.15.0_1 noinitrd
kernel 20261201 6.12.5_1
kernel 20261201 6.12.10_1
mkdir -p "$t/top/@var/lib/void" "$t/esp/grub"
printf '20260101\n' > "$t/top/@var/lib/void/current"
printf 'console=tty0\nconsole=ttyS0,115200\n' > "$t/top/@var/lib/void/kernel-args"

export VOID_TOP="$t/top" VOID_ESP="$t/esp" VOID_ROOT_UUID="$uuid"

# --- void-grub: default from the current file -------------------------------
cfg=$t/esp/grub/grub.cfg
if $sh "$bin/void-grub" --root "$t/top" --uuid "$uuid" --write "$cfg" 2> "$t/err"; then
    ok "void-grub writes a config"
else
    bad "void-grub writes a config"; cat "$t/err"
fi
grep -q "skipping deployment 20260601" "$t/err" && ok "warns about 20260601" ||
    bad "warns about 20260601"
syntax "$cfg" "(default from current)"
expect "default names current" "$cfg" "set default=void-20260101"
expect "fallback = other entries" "$cfg" 'set fallback="0"'
expect "entry ID for 20261201" "$cfg" 'menuentry "Void (20261201)" --id void-20261201 {'
expect "entry ID for 20260101" "$cfg" 'menuentry "Void (20260101)" --id void-20260101 {'
reject "unbootable 20260601 left out" "$cfg" "20260601"
expect "20261201 boots its newest kernel" "$cfg" \
    "    linux /deploy/20261201/boot/vmlinuz-6.12.10_1 root=UUID=$uuid rootflags=subvol=deploy/20261201,ro rootfstype=btrfs ro console=tty0 console=ttyS0,115200"
expect "20261201 initramfs matches" "$cfg" \
    "    initrd /deploy/20261201/boot/initramfs-6.12.10_1.img"
expect "20260101 boots its own kernel" "$cfg" \
    "    linux /deploy/20260101/boot/vmlinuz-6.1.0_1 root=UUID=$uuid rootflags=subvol=deploy/20260101,ro rootfstype=btrfs ro console=tty0 console=ttyS0,115200"
expect "20260101 initramfs matches" "$cfg" \
    "    initrd /deploy/20260101/boot/initramfs-6.1.0_1.img"
expect "search by UUID" "$cfg" "    search --no-floppy --fs-uuid --set=root $uuid"
reject "no root.uuid file used" "$cfg" "root.uuid"
[ ! -e "$cfg.new" ] && ok "no .new file left" || bad "no .new file left"

# --- void-grub: --id wins, no kernel-args file gives the default args --------
rm "$t/top/@var/lib/void/kernel-args"
$sh "$bin/void-grub" --root "$t/top" --uuid "$uuid" --id 20261201 > "$t/out.cfg" 2>/dev/null
syntax "$t/out.cfg" "(--id)"
expect "--id sets default" "$t/out.cfg" "set default=void-20261201"
expect "fallback after --id" "$t/out.cfg" 'set fallback="1"'
expect "default kernel args" "$t/out.cfg" \
    "    linux /deploy/20261201/boot/vmlinuz-6.12.10_1 root=UUID=$uuid rootflags=subvol=deploy/20261201,ro rootfstype=btrfs ro quiet"
if $sh "$bin/void-grub" --root "$t/top" --uuid "$uuid" --id 20260601 >/dev/null 2>&1; then
    bad "--id of an unbootable deployment is refused"
else
    ok "--id of an unbootable deployment is refused"
fi
if $sh "$bin/void-grub" --root "$t/top" >/dev/null 2>&1; then
    bad "no --uuid on a non-Btrfs root is refused"
else
    ok "no --uuid on a non-Btrfs root is refused"
fi

# --- void-rollback -l with two kernels ---------------------------------------
$sh "$bin/void-rollback" -l > "$t/list" 2>&1
rc=$?
[ "$rc" -eq 0 ] && ok "void-rollback -l exits 0" || { bad "void-rollback -l exits 0"; cat "$t/list"; }
expect "-l shows both kernels" "$t/list" "  20261201  kernel 6.12.10_1 6.12.5_1"
expect "-l marks the default" "$t/list" "  20260101  kernel 6.1.0_1 [default]"
expect "-l shows no kernel" "$t/list" "  20260601  kernel (none)"

# --- void-rollback -t: changes what boots, then current ----------------------
$sh "$bin/void-rollback" -t 20261201 > "$t/rb" 2>&1 && ok "void-rollback -t 20261201" ||
    { bad "void-rollback -t 20261201"; cat "$t/rb"; }
syntax "$cfg" "(after rollback)"
expect "rollback changes the GRUB default" "$cfg" "set default=void-20261201"
expect "rollback records current" "$t/top/@var/lib/void/current" "20261201"
$sh "$bin/void-rollback" -t 20261201 > "$t/rb" 2>&1 &&
    grep -q "already the default" "$t/rb" && ok "rollback to the default is a no-op" ||
    bad "rollback to the default is a no-op"

cp "$cfg" "$t/before.cfg"
if $sh "$bin/void-rollback" -t 20260601 > "$t/rb" 2>&1; then
    bad "rollback to an unbootable deployment is refused"
else
    ok "rollback to an unbootable deployment is refused"
fi
if $sh "$bin/void-rollback" -t 19990101 > "$t/rb" 2>&1; then
    bad "rollback to a missing deployment is refused"
else
    ok "rollback to a missing deployment is refused"
fi
cmp -s "$cfg" "$t/before.cfg" && ok "refused rollbacks leave grub.cfg alone" ||
    bad "refused rollbacks leave grub.cfg alone"
expect "refused rollbacks leave current alone" "$t/top/@var/lib/void/current" "20261201"

printf '3\n' | $sh "$bin/void-rollback" > "$t/rb" 2>&1 && ok "interactive pick 3" ||
    { bad "interactive pick 3"; cat "$t/rb"; }
expect "pick 3 = 20260101" "$t/top/@var/lib/void/current" "20260101"
expect "pick 3 GRUB default" "$cfg" "set default=void-20260101"
if printf 'x\n' | $sh "$bin/void-rollback" > "$t/rb" 2>&1; then
    bad "interactive junk is refused"
else
    ok "interactive junk is refused"
fi

ls -d /tmp/void-rollback.* >/dev/null 2>&1 && bad "work directories removed" ||
    ok "work directories removed"

rm -rf "$t"
if [ "$failed" -eq 0 ]; then
    echo "GRUB TEST: pass"
else
    echo "GRUB TEST: fail"
    exit 1
fi
