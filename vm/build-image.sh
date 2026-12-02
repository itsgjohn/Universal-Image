#!/bin/sh
# Local replacement for "buildah bud". The test container cannot mount the
# overlay that "bud" puts over the build context, so run the same steps as
# ../Containerfile one at a time. Keep this in step with the Containerfile.
# CI still builds from the Containerfile.
#
# Usage: build-image.sh [image-name]
set -eu

repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
image=${1:-localhost/test:latest}
base=ghcr.io/void-linux/void-glibc-full:latest
ctr='image-build'

export STORAGE_DRIVER=vfs
export BUILDAH_ISOLATION=chroot

cleanup() {
    buildah rm "$ctr" >/dev/null 2>&1 || true
}
trap cleanup 0
trap 'exit 1' INT TERM
cleanup

buildah from --name "$ctr" "$base" >/dev/null
buildah copy "$ctr" "$repo/build_files" /ctx >/dev/null
buildah copy "$ctr" "$repo/system_files" /ctx/system_files >/dev/null
# The Universal repository is very slow. Packages fetched beforehand into
# $cache go into the build container's xbps cache, so xbps skips the download
# (it still checks each file's hash and signature). build.sh empties the cache.
cache=${VOID_PKG_CACHE:-/work/vm/cache}
for pkg in "$cache"/*.xbps "$cache"/*.xbps.sig2; do
    [ -f "$pkg" ] || continue
    buildah copy "$ctr" "$pkg" /var/cache/xbps/ >/dev/null
done
buildah run "$ctr" -- sh -c '/ctx/build.sh && /ctx/info.sh'
buildah run "$ctr" -- sh -c 'test -x /usr/bin/noctalia \
    && test -x /usr/bin/mango \
    && ! ldd /usr/bin/noctalia | grep -q "not found"'
# The Containerfile only bind-mounts /ctx; remove the copy made above.
buildah run "$ctr" -- rm -rf /ctx
# Last, as in the Containerfile: copy the directory so the symlink arrives.
buildah copy "$ctr" "$repo/system_files/usr/share/factory/etc" /etc >/dev/null
buildah commit "$ctr" "$image" >/dev/null

echo "built $image"
