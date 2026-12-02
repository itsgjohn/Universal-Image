"""End-to-end test of void-update, void-rollback and pruning on the UEFI disk.

Run vm/make-update.py and vm/build-disk.sh first (the update image must be on
the disk). One run is five boots of the same disk through OVMF and GRUB:
  1. test-A: a failed update leaves nothing behind; then keep files and
     settings are written to @var and a real update from the local
     oci-archive runs, which reboots by itself. This boot alone has a network
     (QEMU user mode), so that void-localize can install a font package.
  2. test-B: marker, current, read-only subvolume, file capability; the kept
     languages, keymaps and fonts; the keyboard layouts are in the Mango config
     and reach the session's environment; then void-rollback to the old deployment and reboot.
  3. test-A again: the rollback is what GRUB boots. Mango uses the layout its
     config names, also over a different XKB_DEFAULT_LAYOUT. A snapshot posing as an
     older deployment is added; a second update (-n, no network) succeeds with
     only a warning, deletes it by itself and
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
EXTRA_FONT = "font-hack-ttf"
KEEP = "/var/lib/void/keep.d"
KEEP_FILES = {
    "locales": ["# languages", "de_DE.UTF-8", "fr_FR.UTF-8"],
    "keymaps": ["de-latin1"],
    "fonts": [EXTRA_FONT],
    "settings": ["VOID_LOCALE=de_DE.UTF-8",
                 "VOID_EXTRA_LOCALES=fr_FR.UTF-8",
                 "VOID_KEYMAP=de-latin1",
                 "VOID_XKB_LAYOUT=de,us",
                 "VOID_XKB_VARIANT=,",
                 "VOID_XKB_OPTIONS=grp:win_space_toggle"],
    "fonts.conf": ["<?xml version='1.0'?>", "<fontconfig></fontconfig>"],
}
KEYMAPS = "/usr/share/kbd/keymaps"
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


def boot(network=False, gpu=False):
    global child
    net = (["-nic", "user,model=virtio-net-pci"] if network
           else ["-net", "none"])
    video = ["-device", "virtio-vga"] if gpu else []
    cmd = [
        "qemu-system-x86_64", "-machine", "q35",
        "-accel", "kvm", "-accel", "tcg,thread=multi", "-cpu", "max",
        "-smp", "4", "-m", "4096",
        "-drive", f"if=pflash,format=qcow2,readonly=on,file={OVMF_CODE}",
        "-drive", f"if=pflash,format=qcow2,file={OVMF_VARS}",
        "-drive", f"file={RUN_IMG},format=qcow2,if=ide,discard=unmap",
        "-display", "none", "-vga", "none",
        "-serial", "stdio", "-monitor", "none", "-no-reboot", *net, *video,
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


def has(command):
    """True if the command succeeds in the VM."""
    return run(f"{command} >/dev/null 2>&1")[0] == 0


def keymap(name):
    return f"find {KEYMAPS} -name '{name}.map*' | grep -q ."


def write_keep_files():
    ok = run(f"mkdir -p {KEEP}")[0] == 0
    for name, lines in KEEP_FILES.items():
        words = " ".join(f'"{line}"' for line in lines)
        ok = run(f"printf '%s\\n' {words} > {KEEP}/{name}")[0] == 0 and ok
    return ok


def check_firmware_prune():
    """The update ran void-prune-firmware on the new deployment, with state and
    log on the live @var (not the new deployment's own /var)."""
    check("firmware: log is on @var",
          has("grep -q 'removed=' /var/log/firmware-prune.log"))
    check("firmware: state file is on @var", has("test -f /var/lib/void/firmware-hw"))
    check("firmware: PCI-only GPU firmware removed (radeon)",
          has("test ! -e /usr/lib/firmware/radeon/ARUBA_me.bin.zst"))
    check("firmware: USB-claimed firmware kept (rtl_bt)", has("test -d /usr/lib/firmware/rtl_bt"))
    check("firmware: other CPU vendor's microcode removed",
          has("grep -q AuthenticAMD /proc/cpuinfo && test ! -e /usr/lib/firmware/intel-ucode"
              " || test ! -e /usr/lib/firmware/amd-ucode"))
    print(value("FWLOG", "tail -n 1 /var/log/firmware-prune.log | cut -c1-200"), flush=True)


def check_localized():
    """Boot 2: what void-localize did to the new deployment."""
    locales = value("LOCALES", "locale -a | tr '\\n' ' '").split()
    check("locales de, fr and en_US compiled",
          {"de_DE.utf8", "fr_FR.utf8", "en_US.utf8"} <= set(locales), str(locales))
    for lang in ("de", "fr"):
        check(f"translations kept: {lang}", has(f"test -d /usr/share/locale/{lang}"))
    check("translations kept: English", has("ls -d /usr/share/locale/en*"))
    check("translations removed: es", has("test ! -e /usr/share/locale/es"))
    check("keymap kept: de-latin1", has(keymap("de-latin1")))
    check("keymap kept: us", has(keymap("us")))
    check("keymap include directories kept",
          has(f"find {KEYMAPS} -path '*/include/*' -type f | grep -q ."))
    check("keymap removed: es", has(f"! {{ {keymap('es')}; }}"))
    check("de-latin1 parses", has("loadkeys -m de-latin1"))
    check("locale.conf", has("grep -qx LANG=de_DE.UTF-8 /etc/locale.conf"))
    check("rc.conf keymap", has("grep -qx 'KEYMAP=\"de-latin1\"' /etc/rc.conf"))
    for line in ("xkb_rules_layout=de,us", "xkb_rules_variant=,",
                 "xkb_rules_options=grp:win_space_toggle"):
        check(f"Mango config: {line}",
              has(f"grep -qx '{line}' /etc/mango/config.conf"))
    check("Mango config: one layout line",
          value("N", "grep -c '^xkb_rules_layout' /etc/mango/config.conf") == "1")
    check("Mango config still starts Noctalia",
          has("grep -qE '^exec_once *= *noctalia' /etc/mango/config.conf"))
    check("fontconfig file installed",
          has(f"cmp {KEEP}/fonts.conf /etc/fonts/local.conf"))
    check("extra font installed", has(f"xbps-query -p pkgver {EXTRA_FONT}"))
    check("extra font files present",
          has("find /usr/share/fonts -name 'Hack*' | grep -q ."))
    check("floor fonts present", has("xbps-query -p pkgver dejavu-fonts-ttf")
          and has("xbps-query -p pkgver nerd-fonts-symbols-ttf"))
    clean = (has("grep -q 'localize finished$' /var/log/localize.log")
             and has("! grep -q warning /var/log/localize.log"))
    check("localize.log: finished without warnings", clean)
    if not clean:
        run("tail -n 15 /var/log/localize.log")
    check("no leftover localize mounts or work directories",
          has("! grep -q void-localize /proc/mounts && ! ls -d /tmp/void-localize.*"))


def check_session_env():
    """Boot 2: the real login chain (tty1 autologin, void-session) with a
    stand-in for Mango that only records its environment. The slimmed test-B
    cannot run the desktop."""
    out = "/tmp/session.env"
    run("printf '%s\\n' '#!/bin/sh' 'env > /tmp/session.env' 'exec sleep 600' "
        "> /var/tmp/fake-mango && chmod 755 /var/tmp/fake-mango && "
        "mount --bind /var/tmp/fake-mango /usr/bin/mango")
    run(f"rm -f {out}; sv down agetty-tty1; pkill -KILL -t tty1; "
        f"sv up agetty-tty1; for i in $(seq 30); do test -s {out} && break; sleep 1; done", 60)
    env = value("XKB", f"grep '^XKB_DEFAULT_' {out} | sort | tr '\\n' ' '").split()
    check("void-session passes the keyboard layouts to Mango",
          env == ["XKB_DEFAULT_LAYOUT=de,us",
                  "XKB_DEFAULT_OPTIONS=grp:win_space_toggle",
                  "XKB_DEFAULT_VARIANT=,"], str(env))
    run("pkill -f 'sleep 600'; umount -l /usr/bin/mango; rm -f /var/tmp/fake-mango")


def mango_layout(config_layout, env_layout):
    """Boot 3: run the real Mango headless on a config naming config_layout
    (written the way void-localize writes it) with XKB_DEFAULT_LAYOUT set to
    env_layout; return the active layout's name."""
    script = "/var/tmp/xkb-test"
    lines = [f"xkb_rules_layout={config_layout}"] if config_layout else []
    lines.append(f'exec_once=sh -c "mmsg get keyboardlayout > {script}/layout 2>&1"')
    words = " ".join(f"'{line}'" for line in lines)
    run(f"rm -rf {script} && mkdir -p {script} && "
        f"printf '%s\\n' {words} > {script}/config.conf && chown -R void {script}")
    run(f"su -s /bin/sh void -c 'XDG_RUNTIME_DIR={script} WLR_BACKENDS=headless "
        f"WLR_RENDERER_ALLOW_SOFTWARE=1 WLR_LIBINPUT_NO_DEVICES=1 XKB_DEFAULT_LAYOUT={env_layout} "
        f"timeout 15 dbus-run-session mango -c {script}/config.conf "
        f"> {script}/mango.log 2>&1'", 60)
    name = value("LAYOUT", f"tr -d '[]' < {script}/layout")
    if not name:
        run(f"tail -n 15 {script}/mango.log")
    run(f"rm -rf {script}")
    return name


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
    boot(network=True)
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

    check("test-A has what will be pruned",
          has("test -d /usr/share/locale/es") and has(keymap("es")))
    check("test-A compiles en_US", "en_US.utf8" in value(
          "LOCALES", "locale -a | tr '\\n' ' '"))
    check("wrote the keep files", write_keep_files())
    check("network is up", run("nm-online -q -t 60", 90)[0] == 0)
    check("names resolve", run("getent hosts repo-default.voidlinux.org", 60)[0] == 0)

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
    check_firmware_prune()
    check_localized()
    check_session_env()

    code, out = run(f"void-rollback -t {OLD_ID}", 120)
    check("void-rollback succeeded", code == 0, f"rc={code}")
    check("current is the old deployment again", value("CUR", "cat /var/lib/void/current") == OLD_ID)
    check("grub.cfg default is the old entry",
          value("DEF", "grep -m1 '^set default' /boot/efi/grub/grub.cfg") == f"set default=void-{OLD_ID}")
    child.sendline("reboot")
    wait_exit(120)

    # ---- boot 3: test-A again ------------------------------------------
    boot(gpu=True)  # Mango needs a GPU device, even headless
    login()
    check("boot 3 marker", value("BUILDID", "cat /usr/share/void/build-id") == "test-A")
    cmdline = value("CMDLINE", "cat /proc/cmdline")
    check("booted the old subvolume", f"subvol=deploy/{OLD_ID}" in cmdline, cmdline[-60:])
    check("current stays the old deployment", value("CUR", "cat /var/lib/void/current") == OLD_ID)
    check("both deployments still on disk", len(deployments().split()) == 2, deployments())
    check("old deployment keeps its translations",
          has("test -d /usr/share/locale/es") and has(keymap("es")))
    german = mango_layout("de,us", "us")
    check("Mango uses the layout in its config", "German" in german, german)
    from_env = mango_layout("", "de")
    check("without a config line Mango follows XKB_DEFAULT_LAYOUT",
          "German" in from_env, from_env)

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
    check("no network: the font is only a warning",
          "localization reported errors" in out)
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
