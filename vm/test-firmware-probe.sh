#!/bin/sh
# Test-only unit test for void-prune-firmware, run in the container as root.
# No VM: it copies the kernel module indexes and the firmware map of a built
# rootfs into a scratch target, mirrors that rootfs's firmware tree as empty
# files (same names, same symlinks), fakes /sys and /proc, and runs the tool
# from this source tree under dash. Ends with "FIRMWARE TEST: pass" or
# "FIRMWARE TEST: fail".
#
# usage: test-firmware-probe.sh ROOTFS
#   ROOTFS is a built image as a directory, e.g. from
#   "buildah from localhost/test" + "buildah mount" (vfs storage).
#
# The fake machine: an AMD CPU and an Intel E810 network card (driver ice).
# Expected after a prune:
#   kept     intel/ice/ddp/ice.pkg and its symlink target (machine hardware),
#            amd-ucode (this CPU's vendor), rtl_bt (a USB driver claims it),
#            a file no module declares (unclaimed)
#   removed  intel-ucode (other vendor), every file the radeon driver
#            declares (PCI-only GPU, absent)
# Then a fresh copy with the card gone keeps ice through firmware-hw, and
# without firmware-hw removes it.
#
# "ok" only echoes and cannot fail, so "A && ok || bad" is a safe if/else.
# shellcheck disable=SC2015
set -u

[ $# -eq 1 ] && [ -d "$1/usr/lib/firmware" ] ||
    { echo "usage: $0 ROOTFS (a directory with usr/lib/firmware)" >&2; exit 2; }
src=$(CDPATH='' cd -- "$1" && pwd)
repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
tool=$repo/system_files/usr/bin/void-prune-firmware
sh='sh'
command -v dash >/dev/null 2>&1 && sh=dash
echo "shell for the tool: $sh"
t=$(mktemp -d /tmp/test-firmware.XXXXXX)
fw=$t/root/usr/lib/firmware
failed=0

ok() { echo "pass: $1"; }
bad() { echo "FAIL: $1"; failed=1; }
# present <name> <path>: a file or symlink exists (glob allowed in path).
present() {
    for p in $2; do
        [ -e "$p" ] || [ -L "$p" ] && { ok "$1"; return; }
    done
    bad "$1"
}
absent() {
    for p in $2; do
        [ -e "$p" ] || [ -L "$p" ] && { bad "$1 ($p)"; return; }
    done
    ok "$1"
}

# fresh_root: a new scratch target from the rootfs (empty firmware files).
fresh_root() {
    rm -rf "$t/root"
    mkdir -p "$t/root/usr/lib" "$t/root/usr/share/void"
    cp -RP --attributes-only "$src/usr/lib/firmware" "$t/root/usr/lib/"
    for d in "$src"/usr/lib/modules/*/; do
        k=$t/root/usr/lib/modules/$(basename "$d")
        mkdir -p "$k"
        for f in modules.alias modules.builtin.modinfo modules.dep; do
            [ ! -f "$d/$f" ] || cp "$d/$f" "$k/"
        done
    done
    cp "$src/usr/share/void/firmware-map" "$t/root/usr/share/void/"
    # Not in the image: Intel microcode (nonfree repo) and an unclaimed file.
    mkdir -p "$fw/intel-ucode"
    : > "$fw/intel-ucode/06-8c-01"
    : > "$fw/void-test-unclaimed.bin.zst"
}

# machine <vendor> <with-card yes|no>: the fake /sys and /proc.
machine() {
    rm -rf "$t/sys" "$t/proc"
    mkdir -p "$t/sys/bus/cpu/devices/cpu0" "$t/proc"
    echo 'cpu:type:x86,ven0002fam0019mod0021:feature:,0000,0001,0002' \
        > "$t/sys/bus/cpu/devices/cpu0/modalias"
    if [ "$2" = yes ]; then
        mkdir -p "$t/sys/bus/pci/devices/0000:01:00.0"
        echo 'pci:v00008086d00001592sv00008086sd00000002bc02sc00i00' \
            > "$t/sys/bus/pci/devices/0000:01:00.0/modalias"
    fi
    printf 'processor\t: 0\nvendor_id\t: %s\n' "$1" > "$t/proc/cpuinfo"
    : > "$t/proc/modules"
}

run() {
    VOID_SYSFS=$t/sys VOID_PROC=$t/proc "$sh" "$tool" "$@" > "$t/out" 2>&1
}

# Broken symlinks (the rootfs may already have some; none may be added).
broken() { find -L "$fw" -type l | sort; }

echo "rootfs: $src"
[ -s "$src/usr/share/void/firmware-map" ] && ok "rootfs has a firmware map" ||
    { bad "rootfs has a firmware map"; echo "FIRMWARE TEST: fail"; exit 1; }
grep -q '^intel/ice/ddp/ice.pkg	ice	' "$src/usr/share/void/firmware-map" &&
    ok "map: ice claims intel/ice/ddp/ice.pkg" || bad "map: ice claims intel/ice/ddp/ice.pkg"
grep -q '^rtl_bt/[^	]*	btrtl	U' "$src/usr/share/void/firmware-map" &&
    ok "map: btrtl firmware is USB" || bad "map: btrtl firmware is USB"

# 1. Refusals: no devices, no map. Nothing may be removed.
fresh_root
n0=$(find "$fw" | wc -l)
rm -rf "$t/sys"; mkdir -p "$t/sys" "$t/proc"; : > "$t/proc/modules"
run --state-root "$t/state" "$t/root" && bad "refuses without devices" ||
    { grep -q 'no device modaliases' "$t/out" && ok "refuses without devices" ||
        bad "refuses without devices"; }
machine AuthenticAMD yes
VOID_FIRMWARE_MAP=$t/none VOID_SYSFS=$t/sys VOID_PROC=$t/proc \
    "$sh" "$tool" --state-root "$t/state" "$t/root" > "$t/out" 2>&1 &&
    bad "refuses without a map" || ok "refuses without a map"
[ "$(find "$fw" | wc -l)" -eq "$n0" ] && ok "refusals removed nothing" ||
    bad "refusals removed nothing"
[ ! -e "$t/state" ] && ok "refusals wrote no state" || bad "refusals wrote no state"

# 2. Dry run changes nothing.
run --dry-run --state-root "$t/state" "$t/root" && ok "dry run exits 0" ||
    { bad "dry run exits 0"; tail -5 "$t/out"; }
grep -q '^would remove: radeon/' "$t/out" && ok "dry run lists radeon" ||
    bad "dry run lists radeon"
[ "$(find "$fw" | wc -l)" -eq "$n0" ] && [ ! -e "$t/state" ] &&
    ok "dry run changed nothing" || bad "dry run changed nothing"

# 3. Intel CPU: the vendor rule flips (dry run).
machine GenuineIntel yes
run --dry-run --state-root "$t/state" "$t/root"
grep -q '^would remove: amd-ucode/' "$t/out" && ok "Intel: amd-ucode removed" ||
    bad "Intel: amd-ucode removed"
grep -q '^would remove: intel-ucode/' "$t/out" && bad "Intel: intel-ucode kept" ||
    ok "Intel: intel-ucode kept"

# 4. The real prune: AMD CPU with the E810 card.
machine AuthenticAMD yes
broken > "$t/broken.before"
run --state-root "$t/state" "$t/root" && ok "prune exits 0" ||
    { bad "prune exits 0"; tail -5 "$t/out"; }
grep '^==>' "$t/out" | sed 's/^/  /'
present "kept intel/ice/ddp/ice.pkg" "$fw/intel/ice/ddp/ice.pkg*"
if [ -L "$fw/intel/ice/ddp/ice.pkg.zst" ] || [ -L "$fw/intel/ice/ddp/ice.pkg" ]; then
    [ -e "$fw/intel/ice/ddp/ice.pkg.zst" ] || [ -e "$fw/intel/ice/ddp/ice.pkg" ] &&
        ok "ice.pkg symlink target kept" || bad "ice.pkg symlink target kept"
fi
present "kept amd-ucode" "$fw/amd-ucode/*"
absent "removed intel-ucode" "$fw/intel-ucode/*"
# Every file the radeon driver (PCI only) asks for is gone. Files it loads
# without declaring them are unclaimed and stay, by design.
left=$(awk -F '\t' '$2 == "radeon" { print $1 }' "$t/root/usr/share/void/firmware-map" |
    while IFS= read -r f; do
        [ -e "$fw/$f.zst" ] || [ -L "$fw/$f.zst" ] || [ -e "$fw/$f" ] && echo "$f"
    done)
nclaimed=$(grep -c '	radeon	' "$t/root/usr/share/void/firmware-map")
[ "$nclaimed" -gt 0 ] && [ -z "$left" ] && ok "removed all $nclaimed radeon-claimed files" ||
    { bad "removed radeon-claimed files"; echo "$left" | head -3; }
present "kept rtl_bt (USB)" "$fw/rtl_bt/*"
present "kept unclaimed file" "$fw/void-test-unclaimed.bin.zst"
grep -q 'unclaimed=' "$t/out" || grep -q 'unclaimed firmware kept: [0-9]' "$t/out" &&
    ok "unclaimed size reported" || bad "unclaimed size reported"
broken > "$t/broken.after"
[ -z "$(comm -13 "$t/broken.before" "$t/broken.after")" ] &&
    ok "no new broken symlinks" ||
    { bad "no new broken symlinks"; comm -13 "$t/broken.before" "$t/broken.after" | head -5; }
grep -qx 'intel/ice/ddp/ice.pkg' "$t/state/var/lib/void/firmware-hw" &&
    ok "firmware-hw records ice.pkg" || bad "firmware-hw records ice.pkg"
grep -q 'radeon' "$t/state/var/lib/void/firmware-hw" &&
    bad "firmware-hw has no radeon" || ok "firmware-hw has no radeon"
[ "$(wc -l < "$t/state/var/log/firmware-prune.log")" -eq 1 ] &&
    ok "one log line on the state root" || bad "one log line on the state root"
[ ! -e "$t/root/var" ] && ok "nothing written to the target's /var" ||
    bad "nothing written to the target's /var"
before=$(find "$src/usr/lib/firmware" \( -type f -o -type l \) | wc -l)
after=$(find "$fw" \( -type f -o -type l \) | wc -l)
echo "  files+links: $before in the rootfs, $after after the prune"

# 5. A fresh deployment, card gone: firmware-hw keeps ice.
fresh_root
machine AuthenticAMD no
run --state-root "$t/state" "$t/root" && ok "second run exits 0" ||
    { bad "second run exits 0"; tail -5 "$t/out"; }
present "card gone: ice.pkg kept by firmware-hw" "$fw/intel/ice/ddp/ice.pkg*"
grep -qx 'intel/ice/ddp/ice.pkg' "$t/state/var/lib/void/firmware-hw" &&
    ok "firmware-hw still has ice.pkg" || bad "firmware-hw still has ice.pkg"
[ "$(wc -l < "$t/state/var/log/firmware-prune.log")" -eq 2 ] &&
    ok "second log line appended" || bad "second log line appended"

# 6. Control: card gone and firmware-hw deleted, so ice goes.
fresh_root
rm -f "$t/state/var/lib/void/firmware-hw"
run --state-root "$t/state" "$t/root" && ok "reset run exits 0" ||
    { bad "reset run exits 0"; tail -5 "$t/out"; }
absent "reset: ice.pkg removed" "$fw/intel/ice/ddp/ice.pkg*"

rm -rf "$t"
if [ "$failed" -eq 0 ]; then echo "FIRMWARE TEST: pass"; else echo "FIRMWARE TEST: fail"; exit 1; fi
