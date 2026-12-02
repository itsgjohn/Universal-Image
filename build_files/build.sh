#!/bin/sh
set -eu

# Void Linux image build script

# step <description>: announce a build step and remember it for on_exit.
current_step='startup'
step() {
    current_step=$1
    echo "==> $1"
}

# On any failure, say which step stopped the build.
on_exit() {
    rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "build.sh FAILED in step: $current_step (exit $rc)" >&2
    fi
}
trap on_exit 0

step "Verifying environment"
if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: this script must run as root" >&2
    exit 1
fi

# Install only the packages that are not already present. The base image
# already contains a few of them, and xbps-install treats those as an error.
install_packages() {
    for pkg in "$@"; do
        if xbps-query --property=pkgver "$pkg" >/dev/null 2>&1; then
            echo "  $pkg: already installed"
        else
            xbps-install -y "$pkg"
        fi
    done
}

# check_packages <name>...: fail once, listing every name that no repository
# provides, so a typo or a renamed package stops the build before any install.
check_packages() {
    missing=''
    for pkg in "$@"; do
        if ! xbps-query -R --property=pkgver "$pkg" >/dev/null 2>&1; then
            missing="$missing $pkg"
        fi
    done
    if [ -n "$missing" ]; then
        echo "ERROR: packages not found in any repository:$missing" >&2
        exit 1
    fi
}

# Package groups, one name per line. All are checked before any is installed.
base_packages="
    base-system
    dash
    dracut
    linux
    linux-firmware
    linux-firmware-network
    linux-firmware-amd
    linux-firmware-intel
    mesa
    mesa-dri
    tzdata
    vulkan-loader
"

boot_packages="
    grub
    grub-x86_64-efi
    efibootmgr
    btrfs-progs
    gptfdisk
"

app_packages="
    dejavu-fonts-ttf
    elinks
    fastfetch
    fish-shell
    foot
    fzf
    gvfs
    gvfs-mtp
    gvfs-afc
    libnotify
    mangowc
    noctalia
    ripgrep
    tmux
    yazi
    zoxide
"

container_packages="
    podman
    crun
    slirp4netns
    fuse-overlayfs
    shadow
    opendoas
"

hardware_packages="
    pipewire
    libspa-bluetooth
    alsa-pipewire
    wireplumber
    wireplumber-elogind
    bluez
    brightnessctl
    dbus
    elogind
    pciutils
    polkit
    NetworkManager
    usbmuxd
    usbutils
    udisks2
    dosfstools
    exfatprogs
    ntfs-3g
    fuse3
"

# Apply the image's own files first: the fstab, runit hooks and dracut
# configuration must exist before packages are configured.
step "Applying system files"
cp -a /ctx/system_files/. /

# Noctalia is distributed in the Universal Void repository. Add it before
# refreshing so the package is available to xbps-install below.
step "Enabling the Universal Void repository"
mkdir -p /etc/xbps.d
cat > /etc/xbps.d/10-universalrepository.conf <<'EOF'
repository=https://universalrepo.pages.dev/void
EOF

# Do not unpack documentation and manual pages into the image in the first
# place. This keeps the image small and also applies to future upgrades.
mkdir -p /etc/xbps.d
cat > /etc/xbps.d/90-no-docs.conf <<'EOF'
noextract=/usr/share/man/*
noextract=/usr/share/doc/*
noextract=/usr/share/info/*
EOF

# Data-center network firmware is very large and is not needed to boot a
# desktop or laptop. Skipping it keeps the unpacked image under the 2 GB cap.
cat > /etc/xbps.d/90-no-bulk-firmware.conf <<'EOF'
noextract=/usr/lib/firmware/mellanox/*
noextract=/usr/lib/firmware/mrvl/prestera/*
EOF

step "Importing the Universal Void repository key"
# The Universal repository is signed with its own RSA key. The first sync
# asks whether to trust it; pipe "y" so the build works without a terminal.
printf 'y\n' | xbps-install -S -y

step "Updating XBPS"

# Update XBPS first, then refresh and upgrade packages.
xbps-install -Syu xbps
xbps-install -Syu

step "Checking package names"
# shellcheck disable=SC2086  # split into one word per package
check_packages $base_packages $boot_packages $app_packages \
    $container_packages $hardware_packages

step "Installing base system, kernel, graphics and initramfs generator"
# shellcheck disable=SC2086  # split into one word per package
install_packages $base_packages

step "Installing boot and filesystem tools"
# shellcheck disable=SC2086  # split into one word per package
install_packages $boot_packages

step "Installing applications"
# shellcheck disable=SC2086  # split into one word per package
install_packages $app_packages

step "Installing container tools"
# shellcheck disable=SC2086  # split into one word per package
install_packages $container_packages

step "Hardware Control"
# shellcheck disable=SC2086  # split into one word per package
install_packages $hardware_packages

step "Configuring runit services"

service_dir=/etc/runit/runsvdir/default
mkdir -p "$service_dir"

for service in udevd dbus elogind polkitd NetworkManager usbmuxd zram void-boot-ok; do
    if [ -d "/etc/sv/$service" ]; then
        ln -sfnT "/etc/sv/$service" "$service_dir/$service"
    else
        echo "ERROR: required runit service not found: $service" >&2
        exit 1
    fi
done

# Only C.utf8 is built in. Enable English before reconfiguring, so that
# glibc-locales compiles it into the locale archive. Other languages are
# compiled per machine from /usr/share/i18n.
step "Enabling the en_US.UTF-8 locale"
sed -i 's/^#[[:space:]]*\(en_US\.UTF-8 UTF-8\)/\1/' /etc/default/libc-locales
if ! grep -q '^en_US\.UTF-8 UTF-8' /etc/default/libc-locales; then
    echo "ERROR: cannot enable en_US.UTF-8 in /etc/default/libc-locales" >&2
    exit 1
fi

step "Reconfiguring installed packages"
xbps-reconfigure -fa

step "Checking the compiled locales"
if ! locale -a | grep -qx 'en_US\.utf8'; then
    echo "ERROR: en_US.UTF-8 was not compiled" >&2
    exit 1
fi

# ESP mountpoint used by the deploy script and by /etc/fstab at boot.
mkdir -p /boot/efi

step "Checking boot files"
if ! ls /boot/vmlinuz-* >/dev/null 2>&1; then
    echo "ERROR: no kernel found in /boot" >&2
    exit 1
fi

if ! ls /boot/initramfs-* >/dev/null 2>&1; then
    echo "ERROR: no initramfs found in /boot - reconfigure the kernel package" >&2
    exit 1
fi

# The root filesystem is Btrfs. If the initramfs cannot mount it, the image
# will not boot, so verify the storage drivers made it in during the build.
initramfs=$(find /boot -maxdepth 1 -name 'initramfs-*.img' -print -quit)
if ! command -v lsinitrd >/dev/null 2>&1; then
    echo "ERROR: lsinitrd not found - cannot verify the initramfs" >&2
    exit 1
fi
for module in btrfs.ko ahci.ko; do
    if ! lsinitrd "$initramfs" | grep -q "$module"; then
        echo "ERROR: initramfs is missing $module" >&2
        exit 1
    fi
done

step "Writing the firmware map"
# void-prune-firmware runs on the installed machine with only sh and awk, so
# the kmod work happens here. One line per (firmware, module) pair, from
# modinfo "firmware:" of every loadable module and modules.builtin.modinfo:
#   <firmware name> TAB <module> TAB <flags>
# Flags: U = the module, or a module that depends on it, has a usb: alias
# (the firmware may serve a plug-in device, so it is always kept);
# A = a built-in module without aliases (always running); - = neither.
fwmap=/usr/share/void/firmware-map
fwtmp=$(mktemp -d)
for kdir in /usr/lib/modules/*/; do
    [ -f "$kdir/modules.dep" ] || continue
    find "$kdir" -type f -name '*.ko*' -exec modinfo {} + >> "$fwtmp/modinfo"
    if [ -f "$kdir/modules.builtin.modinfo" ]; then
        tr '\0' '\n' < "$kdir/modules.builtin.modinfo" >> "$fwtmp/builtin"
    fi
done
touch "$fwtmp/modinfo" "$fwtmp/builtin"
awk -v OFS='\t' '
    function norm(m) { gsub(/-/, "_", m); return m }
    function val(s) { sub(/^[^:]*:[ \t]*/, "", s); return s }
    FNR == 1 { part++ }
    # Loadable modules: modinfo blocks, each starting with "filename:".
    part == 1 && /^filename:/ {
        m = val($0); sub(/.*\//, "", m); sub(/\.ko.*$/, "", m); mod = norm(m)
        next
    }
    part == 1 && /^alias:/ {
        a = val($0); alias[mod] = 1; if (a ~ /^usb:/) usb[mod] = 1; next
    }
    part == 1 && /^firmware:/ { pair[++np] = val($0) "\t" mod; next }
    part == 1 && /^depends:/ {
        n = split(val($0), d, ",")
        for (i = 1; i <= n; i++) if (d[i] != "") { ne++; efrom[ne] = mod; eto[ne] = norm(d[i]) }
        next
    }
    # Built-in modules: "module.key=value" lines.
    part == 2 {
        dot = index($0, "."); eq = index($0, "=")
        if (dot == 0 || eq < dot) next
        mod = norm(substr($0, 1, dot - 1)); key = substr($0, dot + 1, eq - dot - 1)
        v = substr($0, eq + 1); builtin[mod] = 1
        if (key == "alias") { alias[mod] = 1; if (v ~ /^usb:/) usb[mod] = 1 }
        else if (key == "firmware") pair[++np] = v "\t" mod
    }
    END {
        # A module that a USB driver depends on is loaded for that USB device
        # too: pass the flag down the dependency edges until nothing changes.
        do {
            changed = 0
            for (i = 1; i <= ne; i++)
                if ((efrom[i] in usb) && !(eto[i] in usb)) { usb[eto[i]] = 1; changed = 1 }
        } while (changed)
        for (i = 1; i <= np; i++) {
            split(pair[i], p, "\t"); m = p[2]; f = ""
            if (m in usb) f = "U"
            if ((m in builtin) && !(m in alias)) f = f "A"
            if (f == "") f = "-"
            print p[1], m, f
        }
    }
' "$fwtmp/modinfo" "$fwtmp/builtin" | sort -u > "$fwtmp/map"
rm -f "$fwtmp/modinfo" "$fwtmp/builtin"
if [ ! -s "$fwtmp/map" ]; then
    echo "ERROR: the firmware map is empty (no modinfo firmware entries)" >&2
    exit 1
fi
mkdir -p "${fwmap%/*}"
mv "$fwtmp/map" "$fwmap"
chmod 0644 "$fwmap"
rmdir "$fwtmp"
awk -F "\t" '$3 ~ /U/ { u++ } END { printf "  %d firmware entries, %d USB\n", NR, u }' "$fwmap"

step "Cleaning package cache"
xbps-remove -yO
rm -rf /var/cache/xbps/*

step "Removing documentation"

rm -rf /usr/share/man/*
rm -rf /usr/share/info/*
rm -rf /usr/share/doc/*

# Translations (/usr/share/locale) and locale sources (/usr/share/i18n) stay:
# each machine keeps the languages its user picked and removes the rest.

# The image is UEFI-only; the BIOS GRUB modules are pure weight.
rm -rf /usr/lib/grub/i386-pc

step "Removing optional bulk that is not needed to boot"
# Podman uses netavark by default; the legacy CNI plugin binaries are large.
rm -rf /usr/libexec/cni
rm -f /usr/bin/podman-remote

# Extra icon themes, GTK caches and hardware databases are not needed for boot
# and are recreated by packages if they are ever needed.
rm -rf /usr/share/icons/Adwaita
rm -rf /usr/share/gtk-3.0 /usr/share/gtk-4.0
rm -rf /usr/share/misc
rm -rf /usr/share/libwacom /usr/share/hwdata /usr/share/licenses

# Generated caches, bundled installers and introspection data are recreated
# on demand and are not needed to boot.
rm -rf /usr/lib/python3.*/__pycache__
rm -rf /usr/lib/python3.*/ensurepip /usr/lib/python3.*/pydoc_data
rm -f /usr/lib/python3.*/site-packages/imobiledevice.a
rm -rf /usr/lib/girepository-1.0
rm -rf /usr/share/mime
rm -rf /usr/lib/gconv

# Git only needs Perl for its optional email helpers. The image does not need
# Perl to boot or to run any installed app, so drop it and its modules.
rm -rf /usr/lib/perl5 /usr/share/perl5
rm -f /usr/bin/perl /usr/bin/perl5.* /usr/bin/cpan /usr/bin/perldoc /usr/bin/prove

step "Checking that the cleanup worked"
# These patterns are deliberately wider than the ones removed above (any
# Python or Perl version), so a new major version fails the build here instead
# of silently staying in the image. An unmatched pattern stays literal and
# does not exist.
leftover=''
for path in \
    /usr/lib/python[0-9]*/__pycache__ \
    /usr/lib/python[0-9]*/ensurepip \
    /usr/lib/python[0-9]*/pydoc_data \
    /usr/lib/python[0-9]*/site-packages/imobiledevice.a \
    /usr/lib/perl[0-9]* \
    /usr/share/perl[0-9]* \
    /usr/bin/perl \
    /usr/bin/perl[0-9]*; do
    if [ -e "$path" ] || [ -L "$path" ]; then
        leftover="$leftover $path"
    fi
done
if [ -n "$leftover" ]; then
    echo "ERROR: cleanup left these paths behind:$leftover" >&2
    exit 1
fi

step "Void image customization complete"
