"""End-to-end test of void-update, void-rollback and pruning on the UEFI disk.

Run vm/make-update.py and vm/build-disk.sh first (the update image must be on
the disk). One run is five boots of the same disk through OVMF and GRUB:
  1. test-A: a failed update leaves nothing behind; then a real update from
     the local oci-archive, which reboots by itself.
  2. test-B: marker, current, read-only subvolume, file capability; then
     void-rollback to the old deployment and reboot.
  3. test-A again: the rollback is what GRUB boots. A snapshot posing as an
     older deployment is added; a second update (-n) deletes it by itself and
     keeps the three real ones; void-prune refuses the default and the
     running one.
  4. the third deployment: void-prune --dry-run, then -y deletes the oldest.
  5. the newest deployment still boots.
Serial output goes to /work/vm/e2e.log (grep it). Exit 0 = every check passed.
"""
import os
import re
import shutil
import subprocess
import sys
import threading
import time

import pexpect

VM_DIR = "/work/vm"
BASE_IMG = os.path.join(VM_DIR, "base.img")
RUN_IMG = os.path.join(VM_DIR, "e2e.qcow2")
LOG = os.path.join(VM_DIR, "e2e.log")
# An older ID than the base disk's, for the snapshot void-update must delete.
FAKE_ID = "20250101"
OVMF_DIR = "/usr/share/edk2/ovmf"
OVMF_CODE = os.path.join(OVMF_DIR, "OVMF_CODE_4M.qcow2")
OVMF_VARS = os.path.join(VM_DIR, "ovmf-vars-e2e.qcow2")
BUDGET = os.path.join(os.path.dirname(os.path.abspath(__file__)), "budget.sh")
UPDATE_REF = "oci-archive:/var/lib/void/test/update-B.tar"
with open(os.path.join(VM_DIR, "deploy.id"), encoding="utf-8") as f:
    OLD_ID = f.read().strip()

for path in (RUN_IMG, LOG):
    if os.path.exists(path):
        os.remove(path)
subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", "-b", BASE_IMG,
                "-F", "raw", RUN_IMG], check=True)
shutil.copyfile(os.path.join(OVMF_DIR, "OVMF_VARS_4M.qcow2"), OVMF_VARS)
log = open(LOG, "w", encoding="utf-8")
child = None
failures = []


def check(name, ok, detail=""):
    print(f"{'pass' if ok else 'FAIL'}: {name} {detail}".rstrip(), flush=True)
    if not ok:
        failures.append(name)


def watchdog():
    """Kill the VM if the disk budget (container + /work) is exceeded."""
    while True:
        time.sleep(20)
        if subprocess.run(["sh", BUDGET], stdout=subprocess.DEVNULL).returncode:
            print("FAIL: disk budget exceeded, killing the VM", flush=True)
            if child is not None:
                child.terminate(force=True)
            return


def boot():
    global child
    cmd = [
        "qemu-system-x86_64", "-machine", "q35",
        "-accel", "kvm", "-accel", "tcg,thread=multi", "-cpu", "max",
        "-smp", "4", "-m", "4096",
        "-drive", f"if=pflash,format=qcow2,readonly=on,file={OVMF_CODE}",
        "-drive", f"if=pflash,format=qcow2,file={OVMF_VARS}",
        "-drive", f"file={RUN_IMG},format=qcow2,if=ide,discard=unmap",
        "-display", "none", "-vga", "none",
        "-serial", "stdio", "-monitor", "none", "-net", "none", "-no-reboot",
    ]
    child = pexpect.spawn(cmd[0], cmd[1:], timeout=120, encoding="utf-8",
                          codec_errors="replace")
    child.logfile_read = log
    return child


def login():
    """Wait for the serial root shell and set a prompt the echo cannot match."""
    child.expect("GNU GRUB", timeout=60)
    child.expect("login:", timeout=180)
    child.expect("#", timeout=30)
    child.sendline("PS1='PROMPT''> '")
    child.expect("PROMPT> ", timeout=10)


def value(label, command, timeout=60):
    child.sendline(f"printf '%s=[%s]\\n' {label} \"$({command})\"")
    child.expect(label + r"=\[([^\]]*)\]", timeout=timeout)
    result = child.match.group(1).strip()
    child.expect("PROMPT> ", timeout=10)
    return result


def run(command, timeout=60):
    """Run a command; return (exit code, output)."""
    child.sendline(f"{command}; echo RC=$?")
    child.expect(r"\r\nRC=(\d+)", timeout=timeout)
    code = int(child.match.group(1))
    out = child.before
    child.expect("PROMPT> ", timeout=10)
    return code, out


def deployments():
    return value("DEPLOYS", "btrfs subvolume list / | sed -n 's#.* path ##p' "
                 "| grep '^deploy/' | sort | tr '\\n' ' '")


def state():
    return (deployments(),
            value("CUR", "cat /var/lib/void/current"),
            value("CFG", "cksum /boot/efi/grub/grub.cfg"))


def entries():
    """The deployment IDs in grub.cfg's menu, sorted."""
    return value("ENTRIES", "sed -n 's/^menuentry .* --id void-\\([0-9]*\\) .*/\\1/p' "
                 "/boot/efi/grub/grub.cfg | sort | tr '\\n' ' '").split()


def on_disk(*ids):
    return deployments().split() == sorted(f"deploy/{i}" for i in ids)


def boot_into(wanted, label):
    boot()
    login()
    cmdline = value("CMDLINE", "cat /proc/cmdline")
    check(label, f"subvol=deploy/{wanted}," in cmdline, cmdline[-60:])


def wait_exit(timeout):
    """The VM ran 'reboot'; with -no-reboot QEMU exits instead."""
    child.expect(pexpect.EOF, timeout=timeout)
    child.close()


threading.Thread(target=watchdog, daemon=True).start()
new_id = None
try:
    # ---- boot 1: test-A -------------------------------------------------
    boot()
    login()
    check("boot 1 marker", value("BUILDID", "cat /usr/share/void/build-id") == "test-A")
    before = state()
    check("one deployment before the update", before[0] == f"deploy/{OLD_ID}", before[0])
    check("current is the old deployment", before[1] == OLD_ID, before[1])

    code, out = run("void-update -n -r oci-archive:/var/lib/void/test/no-such.tar", 300)
    check("failed update exits non-zero", code != 0, f"rc={code}")
    after = state()
    check("failed update: no leftover deployment", after[0] == before[0], after[0])
    check("failed update: current unchanged", after[1] == before[1], after[1])
    check("failed update: grub.cfg unchanged", after[2] == before[2])
    check("failed update: nothing left mounted",
          value("MNT", "grep -cE 'void-update|void/oci' /proc/mounts || true") == "0")

    child.sendline(f"void-update -r {UPDATE_REF}")
    child.expect(r"new deployment: (\d+)", timeout=60)
    new_id = child.match.group(1)
    child.expect(r"is now the default", timeout=900)
    check("update finished", True, f"new deployment {new_id}")
    wait_exit(120)
    check("update rebooted the VM", True)

    # ---- boot 2: test-B -------------------------------------------------
    boot()
    child.expect("GNU GRUB", timeout=60)
    child.expect(re.escape(f"Void ({new_id})"), timeout=15)
    child.expect(re.escape(f"Void ({OLD_ID})"), timeout=15)
    check("GRUB menu lists both deployments", True)
    child.expect("login:", timeout=180)
    child.expect("#", timeout=30)
    child.sendline("PS1='PROMPT''> '")
    child.expect("PROMPT> ", timeout=10)
    check("boot 2 marker", value("BUILDID", "cat /usr/share/void/build-id") == "test-B")
    cmdline = value("CMDLINE", "cat /proc/cmdline")
    check("booted the new subvolume", f"subvol=deploy/{new_id}" in cmdline, cmdline[-60:])
    check("current is the new deployment", value("CUR", "cat /var/lib/void/current") == new_id)
    check("root mounted read-only", value("ROOTOPTS", "findmnt -no OPTIONS /").split(",")[0] == "ro")
    check("subvolume ro flag set", value("ROFLAG", "btrfs property get -t subvol / ro") == "ro=true")
    check("file capability kept", "cap_net_raw" in value("CAPS", "getcap /usr/bin/iputils-ping"))
    check("grub.cfg default is the new entry",
          value("DEF", "grep -m1 '^set default' /boot/efi/grub/grub.cfg") == f"set default=void-{new_id}")
    check("two deployments on disk", len(deployments().split()) == 2, deployments())

    code, out = run(f"void-rollback -t {OLD_ID}", 120)
    check("void-rollback succeeded", code == 0, f"rc={code}")
    check("current is the old deployment again", value("CUR", "cat /var/lib/void/current") == OLD_ID)
    check("grub.cfg default is the old entry",
          value("DEF", "grep -m1 '^set default' /boot/efi/grub/grub.cfg") == f"set default=void-{OLD_ID}")
    child.sendline("reboot")
    wait_exit(120)

    # ---- boot 3: test-A again ------------------------------------------
    boot()
    login()
    check("boot 3 marker", value("BUILDID", "cat /usr/share/void/build-id") == "test-A")
    cmdline = value("CMDLINE", "cat /proc/cmdline")
    check("booted the old subvolume", f"subvol=deploy/{OLD_ID}" in cmdline, cmdline[-60:])
    check("current stays the old deployment", value("CUR", "cat /var/lib/void/current") == OLD_ID)
    check("both deployments still on disk", len(deployments().split()) == 2, deployments())

    # A read-only snapshot costs almost no disk; a fourth real update would.
    code, out = run("mkdir -p /var/tmp/top && "
                    "mount -t btrfs -o subvolid=5 \"$(findmnt -nvo SOURCE /)\" /var/tmp/top && "
                    f"btrfs subvolume snapshot -r /var/tmp/top/deploy/{OLD_ID} "
                    f"/var/tmp/top/deploy/{FAKE_ID} && umount /var/tmp/top")
    check("added an older deployment", code == 0 and on_disk(FAKE_ID, OLD_ID, new_id), deployments())

    code, out = run(f"void-update -n -r {UPDATE_REF}", 900)
    match = re.search(r"new deployment: (\d+)", out)
    third = match.group(1) if match else "none"
    check("second update succeeded", code == 0 and match is not None, f"rc={code}")
    check("second update takes a newer ID", third > new_id, third)
    check("update deleted only the fourth-newest",
          re.findall(r"deleting deployment (\d+)", out) == [FAKE_ID])
    check("keep=3: three deployments", on_disk(OLD_ID, new_id, third), deployments())
    check("update rewrote grub.cfg", entries() == sorted([OLD_ID, new_id, third]), str(entries()))

    # Here the default (third) and the running one (old) differ.
    before = state()
    for target, kind in ((third, "default"), (OLD_ID, "running")):
        code, out = run(f"void-prune -y {new_id} {target}")
        check(f"void-prune refuses the {kind} deployment",
              code != 0 and f"is the {kind} deployment" in out, f"rc={code}")
    check("refusals changed nothing", state() == before)
    child.sendline("reboot")
    wait_exit(120)

    # ---- boot 4: manual pruning -----------------------------------------
    boot_into(third, "boot 4: the second update booted")
    before = state()
    code, out = run("KEEP_DEPLOYMENTS=2 void-prune --dry-run")
    listed = re.findall(r"^  (\d+)\r*$", out, re.M)
    check("dry run lists only the oldest", code == 0 and listed == [OLD_ID], f"rc={code} {listed}")
    check("dry run changed nothing", state() == before)
    code, out = run("KEEP_DEPLOYMENTS=2 void-prune -y", 120)
    check("void-prune -y succeeded", code == 0, f"rc={code}")
    check("oldest subvolume is gone", on_disk(new_id, third), deployments())
    check("grub.cfg has exactly the two left", entries() == sorted([new_id, third]), str(entries()))
    check("nothing left mounted",
          value("MNT", "grep -c void-prune /proc/mounts || true") == "0")
    child.sendline("reboot")
    wait_exit(120)

    # ---- boot 5: still boots --------------------------------------------
    boot_into(third, "boot 5: boots the newest deployment")
    check("two deployments after reboot", on_disk(new_id, third), deployments())
    child.sendline("poweroff")
    child.expect(pexpect.EOF, timeout=120)
except (pexpect.TIMEOUT, pexpect.EOF) as error:
    failures.append(f"{type(error).__name__} waiting for the VM")
    print(f"FAIL: {type(error).__name__} waiting for the VM; see {LOG}", flush=True)
finally:
    if child is not None:
        child.terminate(force=True)
    log.close()

print("E2E RESULT:", "fail" if failures else "pass", flush=True)
sys.exit(1 if failures else 0)
