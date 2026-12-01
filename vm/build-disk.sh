#!/bin/sh
# Test-only: turn /work/vm/rootfs.tar into a bootable UEFI disk, /work/vm/base.img.
# probe.py boots a copy of it through OVMF and GRUB.
#
# Usage: build-disk.sh
# DEPLOY_ID sets the deployment ID. The default is a fixed past date, so that a
# later update (named after today) never collides with it.
set -eu

repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
vm=/work/vm
rootfs=$vm/rootfs.tar
base=$vm/base.img
id=${DEPLOY_ID:-20260101}

[ -f "$rootfs" ]
[ -f "$vm/home.tar" ]

rm -f "$base" "$vm/run.img" "$vm/run.qcow2" "$vm/disk.uuid" "$vm/deploy.id" \
    "$vm/stage1.out" "$vm/stage1.run.gf" "$vm/grub.cfg"

kernel=$(tar -tf "$rootfs" | sed -n 's#^\./boot/\(vmlinuz-[^ ]*\)$#\1#p' | head -n 1)
[ -n "$kernel" ]
version=${kernel#vmlinuz-}

export LIBGUESTFS_BACKEND=direct
export LIBGUESTFS_MEMSIZE=1024

# Sparse: only the blocks actually written use space on the host.
truncate -s 16G "$base"
# The update image for the end-to-end test (vm/make-update.py) goes on @var.
update=$vm/update-B.tar
if [ -f "$update" ]; then
    upload="mkdir-p /@var/lib/void/test
upload $update /@var/lib/void/test/update-B.tar"
else
    upload="# no update image (run vm/make-update.py first for vm/e2e.py)"
fi
sed -e "s/@ID@/$id/g" "$repo/vm/stage1.gf" |
    awk -v u="$upload" '$0 == "@UPDATE@" { print u; next } { print }' \
        > "$vm/stage1.run.gf"
guestfish --format=raw -a "$base" < "$vm/stage1.run.gf" > "$vm/stage1.out"

uuid=$(tail -n 1 "$vm/stage1.out")
[ -n "$uuid" ]
printf '%s\n' "$uuid" > "$vm/disk.uuid"
printf '%s\n' "$id" > "$vm/deploy.id"

# grub.cfg comes from the image's own void-grub, run here on a stand-in tree
# with the same deployment, kernel file names and @var state as the disk.
fake=$vm/grub-top
rm -rf "$fake"
mkdir -p "$fake/deploy/$id/boot" "$fake/@var/lib/void"
: > "$fake/deploy/$id/boot/vmlinuz-$version"
: > "$fake/deploy/$id/boot/initramfs-$version.img"
printf '%s\n' "$id" > "$fake/@var/lib/void/current"
printf 'console=tty0 console=ttyS0,115200\n' > "$fake/@var/lib/void/kernel-args"
sh "$repo/system_files/usr/bin/void-grub" --root "$fake" --uuid "$uuid" \
    --write "$vm/grub.cfg"
rm -rf "$fake"
guestfish --format=raw -a "$base" -m /dev/sda1 upload "$vm/grub.cfg" /grub/grub.cfg
rm -f "$vm/stage1.run.gf"

ls -lh "$base"
du -h "$base"
printf 'disk UUID: %s\ndeployment: %s\nkernel: %s\n' "$uuid" "$id" "$version"
