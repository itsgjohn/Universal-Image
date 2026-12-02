"""Boot the test disk through OVMF and GRUB, then check the running system.

Run vm/build-disk.sh first. The full serial output goes to /work/vm/probe.log;
only the evidence lines are printed here. Exit 0 means every check passed.
"""
import os
import re
import shutil
import subprocess
import sys

import pexpect

VM_DIR = "/work/vm"
BASE_IMG = os.path.join(VM_DIR, "base.img")
RUN_IMG = os.path.join(VM_DIR, "run.qcow2")
LOG = os.path.join(VM_DIR, "probe.log")
OVMF_DIR = "/usr/share/edk2/ovmf"
OVMF_CODE = os.path.join(OVMF_DIR, "OVMF_CODE_4M.qcow2")
OVMF_VARS = os.path.join(VM_DIR, "ovmf-vars.qcow2")
QMP = os.path.join(VM_DIR, "qmp-probe.sock")
SCREEN = os.path.join(VM_DIR, "probe-screen.png")
EXPECTED_BUILD_ID = "test-A"
with open(os.path.join(VM_DIR, "deploy.id"), encoding="utf-8") as f:
    DEPLOY_ID = f.read().strip()

# Every run starts from a clean disk and an empty UEFI variable store. The run
# disk is a small qcow2 overlay: writes land in it and base.img stays as built
# (a full copy would cost another 2 GB of the disk cap).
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
    # QEMU uses the first accelerator that works: KVM, else TCG.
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
    "-vnc", "127.0.0.1:1",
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


def passed(message):
    print(f"pass: {message}", flush=True)


try:
    child.expect("GNU GRUB", timeout=60)
    child.expect(re.escape(f"Void ({DEPLOY_ID})"), timeout=15)
    passed(f"GRUB menu on serial with entry 'Void ({DEPLOY_ID})'")
    child.expect("login:", timeout=120)
    passed("login prompt reached")
    child.expect("#", timeout=30)
    # Quoted in two halves so the echoed command does not match the prompt,
    # which would make every later wait return one command early.
    child.sendline("PS1='PROMPT''> '")
    child.expect("PROMPT> ", timeout=10)

    # The output labels are filled in by printf, so the echoed command line
    # cannot satisfy these patterns.
    def read_value(label, command):
        child.sendline(f"printf '%s=[%s]\\n' {label} \"$({command})\"")
        child.expect(label + r"=\[([^\]\r\n]*)\]", timeout=30)
        value = child.match.group(1)
        child.expect("PROMPT> ", timeout=10)
        return value

    boot_checks = [
        ("BUILDID", "cat /usr/share/void/build-id",
         lambda v: v == EXPECTED_BUILD_ID),
        ("EFI", "test -d /sys/firmware/efi && echo yes",
         lambda v: v == "yes"),
        ("CMDLINE", "cat /proc/cmdline",
         lambda v: f"subvol=deploy/{DEPLOY_ID},ro" in v),
        ("ROOTOPTS", "findmnt -no OPTIONS /",
         lambda v: v.split(",")[0] == "ro"),
        ("ESP", "findmnt -no FSTYPE,LABEL /boot/efi",
         lambda v: v.split() == ["vfat", "ESP"]),
    ]
    for label, command, ok in boot_checks:
        value = read_value(label, command)
        if not ok(value):
            raise SystemExit(f"FAIL: {label}=[{value}]")
        passed(f"{label}=[{value}]")

    commands = [
        "sleep 30",
        "echo ==PS==; ps -eo pid,user,args | grep -E 'mango|noctalia|pipewire|wireplumber|void-session|fish' | grep -v grep",
        "echo ==NOCT==; pgrep -a noctalia; tail -20 /home/void/.mango.log",
        "echo ==SERVICES==; ls /var/service 2>/dev/null; sv status /var/service/* 2>/dev/null",
        "echo ==TTY==; cat /etc/sv/agetty-tty1/conf; getent passwd void; getent passwd root",
        "echo ==HOME==; ls -la /home/void; tail -20 /home/void/.mango.log 2>&1",
        "echo ==RUN==; ls -ld /run/user /run/user/1000 2>&1; pgrep -a elogind; ps -eo pid,user,args | grep -E 'elogind|dbus-daemon' | grep -v grep",
        "echo ==START==; ps -eo pid,user,args | head -40",
    ]
    for command in commands:
        child.sendline(command)
        child.expect("PROMPT> ", timeout=90)

    # Idle RAM with the desktop up (Mango + Noctalia): the target is < 500 MB.
    idle = read_value(
        "IDLERAM",
        "awk '/MemTotal/{t=$2} /MemAvailable/{a=$2} END{print int((t-a)/1024)}' /proc/meminfo",
    )
    print(f"IDLE RAM: {idle} MB used (target < 500)", flush=True)
    # Where it goes: kernel/shmem categories, then the biggest processes by RSS.
    child.sendline("echo ==SMAPS==; for n in noctalia mango; do p=$(pgrep -x $n | head -1); echo $n; grep -E 'Rss|Pss|Anon|Shmem' /proc/$p/smaps_rollup | tr '\\n' ' '; echo; grep -E 'Rss|Anon|File|Shmem' /proc/$p/status | tr '\\n' ' '; echo; tr '\\0' ' ' < /proc/$p/cmdline; echo; grep -E 'dri|render|llvm|mesa|swrast|libgallium|zink' /proc/$p/maps | awk '{print $6}' | sort -u | head; done; echo ==ENV==; env | grep -E 'WLR|MESA|LIBGL|QT_|GALLIUM|QSG'; ls /dev/dri; echo ==FREE==; free -m; free -V; echo ==MEM==; grep -E 'MemTotal|MemFree|MemAvailable|^Cached|Buffers|Shmem:|Slab|SUnreclaim|AnonPages|KernelStack|PageTables|Mapped' /proc/meminfo; echo ==TOP==; ps -eo rss,comm --sort=-rss | head -12; echo ==DF==; df -m -x btrfs -x vfat 2>/dev/null | tail -n +2")
    child.expect("PROMPT> ", timeout=30)

    child.sendline("echo ==TOOLS==; sh /usr/share/void-test/check-tools.sh")
    child.expect(r"TOOLS RESULT: (pass|fail)", timeout=240)
    tools_ok = child.match.group(1) == "pass"
    child.expect("PROMPT> ", timeout=10)
    print(f"TOOLS RESULT: {'pass' if tools_ok else 'fail'}", flush=True)

    subprocess.run(
        [sys.executable, os.path.join(os.path.dirname(__file__), "qmp_screendump.py"), QMP, SCREEN],
        check=True,
        stdout=subprocess.DEVNULL,
    )
except (pexpect.TIMEOUT, pexpect.EOF) as error:
    raise SystemExit(
        f"FAIL: {type(error).__name__} waiting for the VM; see {LOG}"
    ) from None
finally:
    child.terminate(force=True)
    child.wait()
    log.close()

if not tools_ok:
    raise SystemExit("void tool checks failed")
