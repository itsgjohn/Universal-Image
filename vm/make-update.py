"""Test-only: build the update image /work/vm/update-B.tar (an oci-archive).

The update image is rootfs.tar (test-A) with a different build marker
(test-B), minus usr/lib/firmware, usr/lib/llvm and every regular file over
4 MiB outside /boot, the kernel modules, libc, libcrypto and language data
(desktop and media libraries, big tools), so it stays small: the update
unpacks about three times inside the VM and the whole test must fit the 10 GB
disk cap. The VM still boots it to a serial login; the desktop is not part of
the update test. It is one gzip-compressed layer, built by streaming, so the
full image is never unpacked on the host. File capabilities and other xattrs
travel in the tar's PAX headers.
"""
import gzip
import hashlib
import io
import json
import os
import sys
import tarfile

VM = "/work/vm"
# Source: rootfs.tar by default; "-" reads a tar from stdin (for example
# guestfish tar-out of the base deployment when rootfs.tar was deleted).
SRC = sys.argv[1] if len(sys.argv) > 1 else os.path.join(VM, "rootfs.tar")
OUT = os.path.join(VM, "update-B.tar")
LAYER_TMP = os.path.join(VM, "update-layer.tmp")
MARKER = "./usr/share/void/build-id"
DROP = ("./usr/lib/firmware", "./usr/lib/llvm")
# libc and libcrypto are over 4 MiB but every program needs them. Language
# data is kept whole: the update test prunes and compiles it.
KEEP_BIG = ("./boot/", "./usr/lib/modules/", "./usr/lib/libc.so.6",
            "./usr/lib/libcrypto.so.3", "./usr/lib/locale/",
            "./usr/share/locale/", "./usr/share/i18n/")
BIG = 4 << 20


class Hashing:
    """File wrapper that hashes and counts everything written to it."""

    def __init__(self, f):
        self.f, self.h, self.n = f, hashlib.sha256(), 0

    def write(self, data):
        self.h.update(data)
        self.n += len(data)
        return self.f.write(data)

    def flush(self):
        self.f.flush()


# Pass 1: filtered tar -> uncompressed hash (diff_id) + gzip file (blob).
diff = hashlib.sha256()


class DiffWriter:
    def __init__(self, gz):
        self.gz = gz

    def write(self, data):
        diff.update(data)
        return self.gz.write(data)

    def flush(self):
        pass


with open(LAYER_TMP, "wb") as raw:
    blob = Hashing(raw)
    gz = gzip.GzipFile(fileobj=blob, mode="wb", compresslevel=6, mtime=0)
    out = tarfile.open(fileobj=DiffWriter(gz), mode="w|", format=tarfile.PAX_FORMAT)
    src_tar = (tarfile.open(fileobj=sys.stdin.buffer, mode="r|") if SRC == "-"
               else tarfile.open(SRC))
    with src_tar as src:
        for m in src:
            name = m.name if m.name.startswith("./") else "./" + m.name
            if name.startswith(DROP):
                continue
            if m.isreg() and m.size > BIG and not name.startswith(KEEP_BIG) \
                    and name != MARKER:
                continue
            if name == MARKER:
                data = b"test-B\n"
                m.size = len(data)
                out.addfile(m, io.BytesIO(data))
            elif m.isreg():
                out.addfile(m, src.extractfile(m))
            else:
                out.addfile(m)
    out.close()
    gz.close()

diff_id = "sha256:" + diff.hexdigest()
blob_hex = blob.h.hexdigest()
blob_size = blob.n

config = json.dumps({
    "architecture": "amd64", "os": "linux",
    "config": {"Cmd": ["/bin/sh"]},
    "rootfs": {"type": "layers", "diff_ids": [diff_id]},
    "history": [{"created_by": "vm/make-update.py"}],
}).encode()
config_hex = hashlib.sha256(config).hexdigest()
manifest = json.dumps({
    "schemaVersion": 2,
    "mediaType": "application/vnd.oci.image.manifest.v1+json",
    "config": {"mediaType": "application/vnd.oci.image.config.v1+json",
               "digest": "sha256:" + config_hex, "size": len(config)},
    "layers": [{"mediaType": "application/vnd.oci.image.layer.v1.tar+gzip",
                "digest": "sha256:" + blob_hex, "size": blob_size}],
}).encode()
manifest_hex = hashlib.sha256(manifest).hexdigest()
index = json.dumps({
    "schemaVersion": 2,
    "manifests": [{"mediaType": "application/vnd.oci.image.manifest.v1+json",
                   "digest": "sha256:" + manifest_hex, "size": len(manifest),
                   "annotations": {"org.opencontainers.image.ref.name": "update-b"}}],
}).encode()


def add_bytes(t, name, data):
    info = tarfile.TarInfo(name)
    info.size = len(data)
    t.addfile(info, io.BytesIO(data))


with tarfile.open(OUT, "w") as t:
    add_bytes(t, "oci-layout", b'{"imageLayoutVersion": "1.0.0"}')
    add_bytes(t, "index.json", index)
    add_bytes(t, f"blobs/sha256/{manifest_hex}", manifest)
    add_bytes(t, f"blobs/sha256/{config_hex}", config)
    info = t.gettarinfo(LAYER_TMP, f"blobs/sha256/{blob_hex}")
    with open(LAYER_TMP, "rb") as f:
        t.addfile(info, f)
os.remove(LAYER_TMP)
print(f"{OUT}: {os.path.getsize(OUT) >> 20} MiB, layer {blob_size >> 20} MiB")
