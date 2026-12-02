#!/bin/sh
set -eu

repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
vm=/work/vm
image=${1:-localhost/test:latest}
# Test-only marker in /usr/share/void/build-id, so the VM test can tell which
# image it booted.
build_id=${BUILD_ID:-test-A}

# Same defaults as build-image.sh: this container cannot use overlay storage.
export STORAGE_DRIVER="${STORAGE_DRIVER:-vfs}"
export BUILDAH_ISOLATION="${BUILDAH_ISOLATION:-chroot}"

mkdir -p "$vm"
rm -rf "${vm:?}/skel" "${vm:?}/rootfs.tar" "${vm:?}/home.tar"

buildah rm vm-rootfs >/dev/null 2>&1 || true

buildah from --name vm-rootfs "$image" >/dev/null
buildah copy vm-rootfs "$repo/vm/agetty-tty1.conf" /etc/sv/agetty-tty1/conf
buildah copy vm-rootfs "$repo/vm/agetty-serial.conf" /etc/sv/agetty-serial/conf

buildah copy vm-rootfs "$repo/vm/check-tools.sh" /usr/share/void-test/check-tools.sh
buildah copy vm-rootfs "$repo/vm/bootcount-vm.sh" /usr/share/void-test/bootcount-vm.sh

# Single-quoted so the shell inside the container expands "$1".
# shellcheck disable=SC2016
buildah run vm-rootfs -- sh -c '
set -eu
useradd -M -G wheel,audio,video,input -s /usr/bin/void-session void
printf "%s\n" "void:void" | chpasswd
printf "%s\n" "root:void" | chpasswd
ln -sfn /etc/sv/agetty-ttyS0 /etc/runit/runsvdir/default/agetty-ttyS0
printf "%s\n" "$1" > /usr/share/void/build-id
' sh "$build_id"

# With vfs storage a container is a plain directory, so tar it directly
# instead of committing, pushing and unpacking more full copies (disk cap).
# --xattrs-include keeps file capabilities (security.capability).
dir=$(buildah mount vm-rootfs)
tar --numeric-owner --xattrs --xattrs-include='*' --acls -C "$dir" \
    -cf "$vm/rootfs.tar" .
buildah umount vm-rootfs >/dev/null

mkdir -p "$vm/skel"
tar -xf "$vm/rootfs.tar" -C "$vm/skel" ./etc/skel
tar -C "$vm/skel/etc/skel" --owner=1000 --group=1000 \
    -cf "$vm/home.tar" .

buildah rm vm-rootfs >/dev/null
rm -rf "$vm/skel"

ls -lh "$vm/rootfs.tar" "$vm/home.tar"