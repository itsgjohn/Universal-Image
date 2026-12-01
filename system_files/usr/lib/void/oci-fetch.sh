#!/bin/sh
# Fetch an OCI image with Podman and unpack its root filesystem.
#
# usage: oci-fetch.sh <ref> <rootfs-dir> <cache-dir>
#   ref         anything "podman pull" accepts, for example a registry
#               reference or oci-archive:/path/to/image.tar
#   rootfs-dir  directory to unpack into; it must be empty or not exist
#   cache-dir   directory for Podman's small run-time state. Keep the path
#               short: Podman limits it to 50 characters.
#
# The image layers and the exported tar are large, so they go to a private
# directory on the persistent /var (override: VOID_OCI_STORAGE), not to the
# tmpfs on /tmp. A private store also leaves any Podman images already on the
# system alone. Everything but rootfs-dir's contents is removed on exit.

set -eu

SELF_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source-path=SCRIPTDIR source=common.sh
. "$SELF_DIR/common.sh"

[ $# -eq 3 ] || die "usage: oci-fetch.sh <ref> <rootfs-dir> <cache-dir>"
REF=$1
ROOTFS=$2
CACHE=$3

need_root
require_cmds podman tar mktemp

mkdir -p "$ROOTFS" "$CACHE"
[ -z "$(ls -A "$ROOTFS")" ] || die "directory is not empty: $ROOTFS"
# Podman needs absolute paths.
CACHE=$(CDPATH='' cd -- "$CACHE" && pwd)

STORAGE_PARENT=${VOID_OCI_STORAGE:-/var/lib/void/oci}
mkdir -p "$STORAGE_PARENT"
STORE=$(mktemp -d "$STORAGE_PARENT/fetch.XXXXXX")
RUNROOT=$CACHE/run
CTR=
IMAGE=

pm() {
    podman --root "$STORE/root" --runroot "$RUNROOT" "$@"
}

cleanup() {
    [ -z "$CTR" ] || pm rm -f "$CTR" >/dev/null 2>&1 || true
    [ -z "$IMAGE" ] || pm rmi -f "$IMAGE" >/dev/null 2>&1 || true
    # Podman leaves its storage directory mounted on itself.
    umount "$STORE/root/overlay" >/dev/null 2>&1 || true
    rm -rf "$STORE" "$RUNROOT"
}
trap cleanup 0
trap 'exit 1' HUP INT TERM

# "pull -q" prints the image ID, which works for every kind of reference.
pulled=$(pm pull -q "$REF") || die "could not pull $REF"
IMAGE=$(printf '%s\n' "$pulled" | tail -n 1)

# The container is never started. It only gives "export" a filesystem to
# read, so the command is a placeholder and no network is set up.
CTR=$(pm create --network none "$IMAGE" /bin/true) ||
    die "could not create a container from $REF"

pm export -o "$STORE/rootfs.tar" "$CTR" || die "could not export $REF"

# GNU tar restores only user.* attributes by default. --xattrs-include also
# restores file capabilities (security.capability).
tar --numeric-owner --xattrs --xattrs-include='*' --acls \
    -C "$ROOTFS" -xpf "$STORE/rootfs.tar" ||
    die "could not unpack $REF"
