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
# Single quotes keep GRUB and child-shell variables literal on purpose.
# shellcheck disable=SC2015,SC2016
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
    "    linux /deploy/20261201/boot/vmlinuz-6.12.10_1 root=UUID=$uuid rootflags=subvol=deploy/20261201,ro rootfstype=btrfs ro console=tty0 console=ttyS0,115200 panic=10"
expect "20261201 initramfs matches" "$cfg" \
    "    initrd /deploy/20261201/boot/initramfs-6.12.10_1.img"
expect "20260101 boots its own kernel" "$cfg" \
    "    linux /deploy/20260101/boot/vmlinuz-6.1.0_1 root=UUID=$uuid rootflags=subvol=deploy/20260101,ro rootfstype=btrfs ro console=tty0 console=ttyS0,115200 panic=10"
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
    "    linux /deploy/20261201/boot/vmlinuz-6.12.10_1 root=UUID=$uuid rootflags=subvol=deploy/20261201,ro rootfstype=btrfs ro quiet panic=10"
# A machine's own panic= wins; void-grub adds no second one.
printf 'quiet panic=0\n' > "$t/top/@var/lib/void/kernel-args"
$sh "$bin/void-grub" --root "$t/top" --uuid "$uuid" --id 20261201 > "$t/panic.cfg" 2>/dev/null
expect "machine panic= kept" "$t/panic.cfg" \
    "    linux /deploy/20261201/boot/vmlinuz-6.12.10_1 root=UUID=$uuid rootflags=subvol=deploy/20261201,ro rootfstype=btrfs ro quiet panic=0"
rm "$t/top/@var/lib/void/kernel-args"

# --- void-grub: boot-counting header ------------------------------------------
# The header follows "set default" so it can override it; GRUB has no
# arithmetic, so the tries count down by an if chain.
expect "header loads only our variables" "$t/out.cfg" \
    '    load_env -f "$prefix/grubenv" void_trial void_tries void_good'
expect "header checks for the block" "$t/out.cfg" 'if [ -s "$prefix/grubenv" ]; then'
expect "header saves the count" "$t/out.cfg" '    save_env -f "$prefix/grubenv" void_tries'
expect "header falls back to void_good" "$t/out.cfg" '            set default="void-$void_good"'
chain=$(sed -n '/^if \[ -n "$void_trial" \]/,/^fi$/p' "$t/out.cfg" |
    sed -n 's/^ *\(if\|elif\) \[ "$void_tries" = \([0-9]\) \]; then$/\2/p; s/^ *set void_tries=\([0-9]\)$/>\1/p' |
    tr '\n' ' ')
[ "$chain" = "3 >2 2 >1 1 >0 >0 " ] && ok "tries chain 3>2>1>0, then 0" ||
    { bad "tries chain 3>2>1>0, then 0"; echo "  got: $chain"; }
d=$(grep -n '^set default=' "$t/out.cfg" | cut -d: -f1)
h=$(grep -n '^if \[ -n "$void_trial" \]' "$t/out.cfg" | cut -d: -f1)
m=$(grep -n '^menuentry' "$t/out.cfg" | head -n 1 | cut -d: -f1)
[ -n "$d" ] && [ -n "$h" ] && [ -n "$m" ] && [ "$d" -lt "$h" ] && [ "$h" -lt "$m" ] &&
    ok "header after set default, before the entries" ||
    bad "header after set default, before the entries"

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

# --- boot-counting block (grubenv) on the ESP --------------------------------
lib=$repo/system_files/usr/lib/void/common.sh
env=$t/esp/grub/grubenv
ed=$(command -v grub-editenv || command -v grub2-editenv)
if [ -z "$ed" ]; then
    bad "grub-editenv installed (needed for the boot-counting tests)"
fi
$sh "$bin/void-grub" --root "$t/top" --uuid "$uuid" --id 20261201 > "$t/notrial.cfg" 2>/dev/null
$sh -c '. "$1"; trial_start "$2" 20261201 20260101' sh "$lib" "$t/esp" &&
    ok "trial_start creates the block" || bad "trial_start creates the block"
[ "$(wc -c < "$env")" -eq 1024 ] && ok "block is 1024 bytes (GRUB save_env needs that)" ||
    bad "block is 1024 bytes (GRUB save_env needs that)"
"$ed" "$env" list > "$t/envlist" 2>&1
expect "void_trial set" "$t/envlist" "void_trial=20261201"
expect "void_tries = 3" "$t/envlist" "void_tries=3"
expect "void_good set" "$t/envlist" "void_good=20260101"
v=$($sh -c '. "$1"; bootenv_get "$2" void_good' sh "$lib" "$t/esp")
[ "$v" = 20260101 ] && ok "bootenv_get reads void_good" || bad "bootenv_get reads void_good ($v)"
v=$($sh -c '. "$1"; bootenv_get "$2" void_nothing' sh "$lib" "$t/esp")
[ -z "$v" ] && ok "bootenv_get: unset is empty" || bad "bootenv_get: unset is empty"
$sh "$bin/void-grub" --root "$t/top" --uuid "$uuid" --id 20261201 > "$t/trial.cfg" 2>/dev/null
cmp -s "$t/notrial.cfg" "$t/trial.cfg" && ok "grub.cfg does not depend on the trial" ||
    bad "grub.cfg does not depend on the trial"

# Pruning keeps the trial and its fallback. Five deployments, KEEP 1: the
# default (20261201) is the trial, the fallback 20260101 is the oldest.
kernel 20260201 6.1.0_1
kernel 20260301 6.1.0_1
printf '20261201\n' > "$t/top/@var/lib/void/current"
pl=$(KEEP_DEPLOYMENTS=1 $sh -c '. "$1"; prune_list "$2" "$3"' sh "$lib" "$t/top" "$t/esp" | tr '\n' ' ')
[ "$pl" = "20260601 20260301 20260201 " ] && ok "prune keeps trial and fallback" ||
    { bad "prune keeps trial and fallback"; echo "  got: $pl"; }
pl=$(KEEP_DEPLOYMENTS=1 $sh -c '. "$1"; prune_list "$2"' sh "$lib" "$t/top" | tr '\n' ' ')
[ "$pl" = "20260601 20260301 20260201 20260101 " ] && ok "without the ESP only the default is kept" ||
    { bad "without the ESP only the default is kept"; echo "  got: $pl"; }

# A rollback ends the trial, also a rollback to the trial itself.
$sh "$bin/void-rollback" -t 20261201 > "$t/rb" 2>&1
grep -q "ended the boot-counting trial of 20261201" "$t/rb" && ok "rollback to the trial ends it" ||
    { bad "rollback to the trial ends it"; cat "$t/rb"; }
$sh -c '. "$1"; trial_start "$2" 20261201 20260101' sh "$lib" "$t/esp"
$sh "$bin/void-rollback" -t 20260301 > "$t/rb" 2>&1 && ok "rollback with a trial active" ||
    { bad "rollback with a trial active"; cat "$t/rb"; }
"$ed" "$env" list > "$t/envlist" 2>&1
reject "rollback cleared void_trial" "$t/envlist" "void_trial"
reject "rollback cleared void_good" "$t/envlist" "void_good"
[ "$(wc -c < "$env")" -eq 1024 ] && ok "block still 1024 bytes" || bad "block still 1024 bytes"
$sh -c '. "$1"; trial_clear "$2"' sh "$lib" "$t/esp" && ok "trial_clear without a trial" ||
    bad "trial_clear without a trial"

ls -d /tmp/void-rollback.* >/dev/null 2>&1 && bad "work directories removed" ||
    ok "work directories removed"

rm -rf "$t"
if [ "$failed" -eq 0 ]; then
    echo "GRUB TEST: pass"
else
    echo "GRUB TEST: fail"
    exit 1
fi
