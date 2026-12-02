"""Automount in the VM: a hot-plugged USB stick mounts itself, an internal disk does not.

Run vm/build-disk.sh first. Boots a qcow2 overlay on base.img (base.img stays
as built) with 1 GB RAM, an extra internal SATA disk (FAT, label INTERNAL, not
mounted by anything) and a USB controller. Once the desktop session is up, a
FAT image (label USBSTICK, holding a file) is plugged in over QMP
(`device_add usb-storage`). With no user action it must appear under
/run/media/void/USBSTICK and be readable by the user; the internal disk must
stay unmounted. Then the stick is unplugged and its mount must go away.
A stick plugged in before the session is not tested here (void-automount
scans for those at start).

The full serial output goes to /work/vm/automount.log. Exit 0 means every
check passed. Scratch images are deleted at the end.
"""
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time

import pexpect

VM_DIR = "/work/vm"
BASE_IMG = os.path.join(VM_DIR, "base.img")
RUN_IMG = os.path.join(VM_DIR, "run.qcow2")
STICK = os.path.join(VM_DIR, "stick.img")
INTERNAL = os.path.join(VM_DIR, "internal.img")
LOG = os.path.join(VM_DIR, "automount.log")
OVMF_DIR = "/usr/share/edk2/ovmf"
OVMF_CODE = os.path.join(OVMF_DIR, "OVMF_CODE_4M.qcow2")
OVMF_VARS = os.path.join(VM_DIR, "ovmf-vars.qcow2")
QMP = os.path.join(VM_DIR, "qmp-automount.sock")


def make_fat(path, label, marker):
    """A 16 MB raw FAT image with a label and one file, made with guestfish."""
    if os.path.exists(path):
        os.remove(path)
    subprocess.run(["truncate", "-s", "16M", path], check=True)
    script = f"run\nmkfs vfat /dev/sda label:{label}\nmount /dev/sda /\nwrite /marker.txt {marker}\n"
    subprocess.run(
        ["guestfish", "--format=raw", "-a", path],
        input=script, text=True, check=True,
        env={**os.environ, "LIBGUESTFS_BACKEND": "direct"},
        stdout=subprocess.DEVNULL,
    )


def qmp(commands):
    """Send QMP commands in order; return the replies."""
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(QMP)
    f = s.makefile("rwb")
    json.loads(f.readline())
    replies = []
    for command in [{"execute": "qmp_capabilities"}] + commands:
        f.write(json.dumps(command).encode() + b"\n")
        f.flush()
        while True:
            reply = json.loads(f.readline())
            if "event" not in reply:
                break
        replies.append(reply)
    s.close()
    return replies


def cleanup():
    for path in (STICK, INTERNAL, RUN_IMG, QMP):
        if os.path.exists(path):
            os.remove(path)


failed = []


def check(ok, message):
    print(f"{'pass' if ok else 'FAIL'}: {message}", flush=True)
    if not ok:
        failed.append(message)


make_fat(STICK, "USBSTICK", "stick-data")
make_fat(INTERNAL, "INTERNAL", "internal-data")
if os.path.exists(RUN_IMG):
    os.remove(RUN_IMG)
subprocess.run(
    ["qemu-img", "create", "-q", "-f", "qcow2", "-b", BASE_IMG, "-F", "raw",
     RUN_IMG],
    check=True,
)
shutil.copyfile(os.path.join(OVMF_DIR, "OVMF_VARS_4M.qcow2"), OVMF_VARS)

cmd = [
    "qemu-system-x86_64",
    "-machine", "q35",
    "-accel", "kvm",
    "-accel", "tcg,thread=multi",
    "-cpu", "max",
    "-smp", "4",
    "-m", os.environ.get("VM_MEM", "1024"),
    "-drive", f"if=pflash,format=qcow2,readonly=on,file={OVMF_CODE}",
    "-drive", f"if=pflash,format=qcow2,file={OVMF_VARS}",
    "-drive", f"file={RUN_IMG},format=qcow2,if=ide,discard=unmap",
    # The internal disk: a second SATA disk, never mounted by the image.
    "-drive", f"file={INTERNAL},format=raw,if=none,id=internal",
    "-device", "ide-hd,drive=internal,bus=ide.2",
    "-device", "qemu-xhci,id=xhci",
    "-display", "none",
    "-vga", "none",
    "-device", "virtio-vga",
    "-qmp", f"unix:{QMP},server,nowait",
    "-serial", "stdio",
    "-monitor", "none",
    "-net", "none",
    "-no-reboot",
]

log = open(LOG, "w", encoding="utf-8")
child = pexpect.spawn(
    cmd[0], cmd[1:], timeout=120, encoding="utf-8", codec_errors="replace"
)
child.logfile_read = log


def run(command, timeout=30):
    """Run a command as root in the VM; return (exit code, output)."""
    child.sendline(f"{command}; echo RC''=$?")
    child.expect(r"RC=(\d+)\r", timeout=timeout)
    code = int(child.match.group(1))
    out = child.before
    child.expect("PROMPT> ", timeout=10)
    return code, out


try:
    child.expect("login:", timeout=180)
    child.expect("#", timeout=30)
    child.sendline("PS1='PROMPT''> '")
    child.expect("PROMPT> ", timeout=10)

    # Wait for the desktop session: the automounter runs as user void.
    for _ in range(40):
        code, _ = run("pgrep -u void -x -f '/bin/sh /usr/bin/void-automount'")
        if code == 0:
            break
        time.sleep(3)
    check(code == 0, "void-automount runs in the session (user void)")
    code, _ = run("pgrep -u void -x udisksctl")
    check(code == 0, "udisksctl monitor is running")
    code, out = run("ls /dev/disk/by-label")
    check("INTERNAL" in out, "internal disk is visible to the system")
    time.sleep(10)
    code, _ = run("findmnt -S LABEL=INTERNAL")
    check(code != 0, "internal disk is not mounted")

    # Plug the stick in. No user action in the VM after this.
    replies = qmp([
        {"execute": "blockdev-add", "arguments": {
            "driver": "raw", "node-name": "stk",
            "file": {"driver": "file", "filename": STICK}}},
        {"execute": "device_add", "arguments": {
            "driver": "usb-storage", "id": "stick", "drive": "stk",
            "bus": "xhci.0"}},
    ])
    check(all("error" not in r for r in replies), "stick plugged in over QMP")
    mounted = False
    for _ in range(30):
        code, _ = run("findmnt /run/media/void/USBSTICK")
        if code == 0:
            mounted = True
            break
        time.sleep(2)
    check(mounted, "stick mounted at /run/media/void/USBSTICK")
    code, out = run("cd / && su -s /bin/sh void -c 'cat /run/media/void/USBSTICK/marker.txt'")
    check("stick-data" in out, "user void can read the stick")
    code, _ = run("findmnt -S LABEL=INTERNAL")
    check(code != 0, "internal disk still not mounted")
    code, out = run("tail -n 5 /home/void/.automount.log")
    print(out.replace("\r", ""), flush=True)
    check("void-automount: Mounted" in out, "automount log reports the mount")

    # Unplug: the mount must go away (udisks cleans up the mount point).
    qmp([{"execute": "device_del", "arguments": {"id": "stick"}}])
    gone = False
    for _ in range(15):
        code, _ = run("findmnt /run/media/void/USBSTICK")
        if code != 0:
            gone = True
            break
        time.sleep(2)
    check(gone, "mount removed after unplugging")

    code, out = run(
        "awk '/MemTotal/{t=$2} /MemAvailable/{a=$2} END{print \"IDLE\"\":\" int((t-a)/1024)}' /proc/meminfo"
    )
    m = re.search(r"IDLE:(\d+)", out)
    if m:
        print(f"RAM used after the test: {m.group(1)} MB (target < 500)")
except (pexpect.TIMEOUT, pexpect.EOF) as error:
    failed.append(f"{type(error).__name__} waiting for the VM; see {LOG}")
finally:
    child.terminate(force=True)
    child.wait()
    log.close()
    cleanup()

print("AUTOMOUNT TEST:", "fail" if failed else "pass")
sys.exit(1 if failed else 0)
