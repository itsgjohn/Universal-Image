"""Boot counting in the VM: a broken update falls back, a good one is kept.

Run vm/build-disk.sh first. Boots a qcow2 overlay on base.img (base.img is
left as built) in one QEMU run that reboots in place:

1. test-A boots; no trial is active.
2. A snapshot of test-A with a broken init (PID 1 exits, the kernel panics,
   panic=10 reboots) is committed as an update on trial. GRUB must count the
   tries down 2, 1, 0 over three failed boots, then boot test-A; void-boot-ok
   makes test-A the default again (current, grub.cfg), ends the trial, keeps
   the failed deployment and leaves a note that void-session shows.
3. An unbroken snapshot (build ID test-GOOD) is committed on trial. It boots,
   and once Mango has run for 60 s void-boot-ok ends the trial.

The full serial output goes to /work/vm/bootcount.log; only evidence lines
are printed. Exit 0 means every check passed.
"""
import os
import re
import shutil
import subprocess
import time

import pexpect

VM_DIR = "/work/vm"
REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BASE_IMG = os.path.join(VM_DIR, "base.img")
RUN_IMG = os.path.join(VM_DIR, "run.qcow2")
LOG = os.path.join(VM_DIR, "bootcount.log")
OVMF_DIR = "/usr/share/edk2/ovmf"
OVMF_CODE = os.path.join(OVMF_DIR, "OVMF_CODE_4M.qcow2")
OVMF_VARS = os.path.join(VM_DIR, "ovmf-vars.qcow2")
HELPER = "sh /usr/share/void-test/bootcount-vm.sh"
with open(os.path.join(VM_DIR, "deploy.id"), encoding="utf-8") as f:
    BASE_ID = f.read().strip()
BAD_ID = "20261101"
GOOD_ID = "20261102"

if os.path.exists(RUN_IMG):
    os.remove(RUN_IMG)
subprocess.run(
    ["qemu-img", "create", "-q", "-f", "qcow2", "-b", BASE_IMG, "-F", "raw",
     RUN_IMG],
    check=True,
)
shutil.copyfile(os.path.join(OVMF_DIR, "OVMF_VARS_4M.qcow2"), OVMF_VARS)

# No -no-reboot: panics and "reboot" restart the guest in the same run.
cmd = [
    "qemu-system-x86_64",
    "-machine", "q35",
    "-accel", "kvm",
    "-accel", "tcg,thread=multi",
    "-cpu", "max",
    "-smp", "4",
    "-m", os.environ.get("VM_MEM", "4096"),
    "-drive", f"if=pflash,format=qcow2,readonly=on,file={OVMF_CODE}",
    "-drive", f"if=pflash,format=qcow2,file={OVMF_VARS}",
    "-drive", f"file={RUN_IMG},format=qcow2,if=ide,discard=unmap",
    "-display", "none",
    "-vga", "none",
    "-device", "virtio-vga",
    "-serial", "stdio",
    "-monitor", "none",
    "-net", "none",
]

log = open(LOG, "w", encoding="utf-8")
child = pexpect.spawn(
    cmd[0], cmd[1:], timeout=120, encoding="utf-8", codec_errors="replace"
)
child.logfile_read = log
failures = []


def passed(message):
    print(f"pass: {message}", flush=True)


def check(message, ok, detail=""):
    if ok:
        passed(message)
    else:
        print(f"FAIL: {message} {detail}", flush=True)
        failures.append(message)


def login():
    child.expect("login:", timeout=180)
    child.expect("#", timeout=30)
    # Quoted in two halves so the echoed command does not match the prompt.
    child.sendline("PS1='PROMPT''> '")
    child.expect("PROMPT> ", timeout=10)


def read_value(label, command, timeout=30):
    child.sendline(f"printf '%s=[%s]\\n' {label} \"$({command})\"")
    child.expect(label + r"=\[([^\]\r\n]*)\]", timeout=timeout)
    value = child.match.group(1)
    child.expect("PROMPT> ", timeout=10)
    return value


def state():
    child.sendline(f"{HELPER} state")
    # Up to the line end: a trailing \S* would also match a half-arrived line.
    child.expect(r"STATE (trial=\S* tries=\S* good=\S* current=\S* default=\S*)\r",
                 timeout=30)
    value = child.match.group(1)
    child.expect("PROMPT> ", timeout=10)
    return value


def wait_for(label, command, want, seconds):
    """Poll a shell command in the VM until it prints `want`."""
    end = time.time() + seconds
    value = ""
    while time.time() < end:
        value = read_value(label, command)
        if value == want:
            return value
        time.sleep(5)
    return value


def grub_trial(trial, tries, boots):
    pattern = (rf"void: trial {trial}, tries left {tries}, "
               rf"booting void-{boots}")
    child.expect(pattern, timeout=120)
    passed(f"GRUB: trial {trial}, tries left {tries}, boots {boots}")


try:
    # --- 1. test-A, no trial ---------------------------------------------
    login()
    passed(f"booted {BASE_ID}")
    check("no trial at first boot",
          state() == f"trial= tries= good= current={BASE_ID} default=void-{BASE_ID}")
    log_line = read_value("BOOTOKLOG", "tail -n 1 /var/log/void-boot-ok.log")
    check("void-boot-ok: no trial", "no boot-counting trial" in log_line, log_line)

    # --- 2. broken update: three failed boots, then fallback --------------
    child.sendline(f"{HELPER} make {BAD_ID} test-BAD broken")
    child.expect(rf"made {BAD_ID} \(broken\), fallback {BASE_ID}", timeout=60)
    child.expect("PROMPT> ", timeout=10)
    s = state()
    check("trial started", s == f"trial={BAD_ID} tries=3 good={BASE_ID} "
          f"current={BAD_ID} default=void-{BAD_ID}", s)
    child.sendline("reboot")
    for tries in (2, 1, 0):
        grub_trial(BAD_ID, tries, BAD_ID)
        # The kernel's own panic line.
        child.expect("Kernel panic - not syncing: Attempted to kill init", timeout=120)
        passed(f"boot with {tries} tries left panicked")
    grub_trial(BAD_ID, 0, BASE_ID)
    login()
    cmdline = read_value("CMDLINE", "cat /proc/cmdline")
    check("fallback boots the old deployment",
          f"subvol=deploy/{BASE_ID}," in cmdline and "panic=10" in cmdline, cmdline)
    check("build ID test-A",
          read_value("BUILDID", "cat /usr/share/void/build-id") == "test-A")
    done = wait_for("FELLBACK",
                    "grep -c 'fell back to' /var/log/void-boot-ok.log", "1", 60)
    check("void-boot-ok fell back", done == "1")
    s = state()
    check("trial cleared, old default restored",
          s == f"trial= tries= good= current={BASE_ID} default=void-{BASE_ID}", s)
    note = read_value("NOTE", "tr '\\n' ' ' < /var/lib/void/boot-failed")
    check("note names the failed and the good deployment",
          note.startswith(f"failed={BAD_ID} good={BASE_ID} date="), note)
    check("failed deployment kept",
          read_value("KEPT", f"btrfs subvolume list / | grep -c 'deploy/{BAD_ID}$'")
          == "1")
    seen = wait_for(
        "SEEN",
        "cmp -s /var/lib/void/boot-failed "
        "/home/void/.local/state/void/boot-failed-seen && echo yes",
        "yes", 120)
    check("note shown in the session (marked seen)", seen == "yes")
    shown = read_value("SHOWN",
                       "grep -c 'boot-failed note shown' /home/void/.mango.log")
    check("session logged the notice", shown == "1", shown)

    # --- 3. good update: confirmed after Mango runs for 60 s --------------
    child.sendline(f"{HELPER} make {GOOD_ID} test-GOOD")
    child.expect(rf"made {GOOD_ID} \(good\), fallback {BASE_ID}", timeout=60)
    child.expect("PROMPT> ", timeout=10)
    child.sendline("reboot")
    grub_trial(GOOD_ID, 2, GOOD_ID)
    login()
    check("trial boots test-GOOD",
          read_value("BUILDID", "cat /usr/share/void/build-id") == "test-GOOD")
    s = state()
    check("GRUB saved tries=2 for the running trial",
          s == f"trial={GOOD_ID} tries=2 good={BASE_ID} current={GOOD_ID} "
          f"default=void-{GOOD_ID}", s)
    done = wait_for("CONFIRMED",
                    "grep -c 'trial ended' /var/log/void-boot-ok.log", "1", 180)
    check("void-boot-ok confirmed the trial after Mango ran 60 s", done == "1")
    s = state()
    check("trial cleared, new deployment stays default",
          s == f"trial= tries= good= current={GOOD_ID} default=void-{GOOD_ID}", s)
    check("old note removed",
          read_value("NOTEGONE", "test -e /var/lib/void/boot-failed || echo gone")
          == "gone")
    child.sendline("tail -n 4 /var/log/void-boot-ok.log")
    child.expect("PROMPT> ", timeout=10)
except (pexpect.TIMEOUT, pexpect.EOF) as error:
    failures.append(f"{type(error).__name__} waiting for the VM; see {LOG}")
    print(f"FAIL: {failures[-1]}", flush=True)
finally:
    child.terminate(force=True)
    child.wait()
    log.close()
    if os.path.exists(RUN_IMG):
        os.remove(RUN_IMG)

if failures:
    print("BOOTCOUNT TEST: fail")
    raise SystemExit(1)
print("BOOTCOUNT TEST: pass")
