#!/bin/sh
# Test-only unit test for void-localize and for the keyboard settings in
# void-session, run in the container as root. No VM and no network: it builds
# fake deployment roots in a scratch directory and puts stand-ins for chroot,
# mount, umount and the xbps tools first in PATH. Ends with
# "LOCALIZE TEST: pass" or "LOCALIZE TEST: fail".
#
# The tools run under dash when it is installed, as on Void.
#
# "ok" only echoes and cannot fail, so "A && ok || bad" is a safe if/else.
# shellcheck disable=SC2015
set -u

repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
sh='sh'
command -v dash >/dev/null 2>&1 && sh=dash
tool=$repo/system_files/usr/bin/void-localize
echo "shell for the tool: $sh"
t=$(mktemp -d /tmp/test-localize.XXXXXX)
failed=0

ok() { echo "pass: $1"; }
bad() { echo "FAIL: $1"; failed=1; }

has() { [ -e "$2" ] && ok "$1" || bad "$1 (missing $2)"; }
gone() { [ ! -e "$2" ] && [ ! -L "$2" ] && ok "$1" || bad "$1 (still there: $2)"; }
# expect <name> <file> <fixed string>: the file contains the line.
expect() {
    if grep -qxF -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1"; echo "  wanted: $3"; fi
}
# found/reject <name> <file> <fixed string>: some / no line contains it.
found() {
    if grep -qF -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1"; echo "  wanted: $3"; fi
}
reject() {
    if grep -qF -- "$3" "$2" 2>/dev/null; then bad "$1"; else ok "$1"; fi
}
# snapshot <dir>: names, types, link targets and contents of everything in it.
snapshot() {
    (cd "$1" && find . -printf '%p %y %l\n' | sort &&
        find . -type f -exec md5sum {} + | sort)
}

# --- stand-ins ---------------------------------------------------------------
stub=$t/stub
mkdir -p "$stub"
cat > "$stub/chroot" <<'EOF'
#!/bin/sh
# chroot ROOT /usr/bin/localedef -i INPUT -f CHARSET NAME
echo "chroot $*" >> "$STUB_LOG"
for last in "$@"; do :; done
[ "$last" != "${STUB_BAD_LOCALE:-}" ] || exit 4
EOF
cat > "$stub/mount" <<'EOF'
#!/bin/sh
echo "mount $*" >> "$STUB_LOG"
EOF
cat > "$stub/umount" <<'EOF'
#!/bin/sh
echo "umount $*" >> "$STUB_LOG"
EOF
# The fake package database is $STUB_DB/<name>/{files,revdeps}. Every call
# also checks that the deployment's /var/db/xbps leads to its own database.
cat > "$stub/xbps-query" <<'EOF'
#!/bin/sh
root=$2
shift 2
[ "$(readlink "$root/var/db/xbps")" = ../../usr/share/xbps-db ] ||
    echo "NO DATABASE LINK" >> "$STUB_LOG"
case $1 in
    --property=pkgver) [ -d "$STUB_DB/$2" ] ;;
    -l) for d in "$STUB_DB"/*/; do d=${d%/}; echo "ii ${d##*/}-1.0_1  text"; done ;;
    -f) cat "$STUB_DB/$2/files" 2>/dev/null ;;
    -X) cat "$STUB_DB/$2/revdeps" 2>/dev/null; true ;;
    *) exit 1 ;;
esac
EOF
cat > "$stub/xbps-install" <<'EOF'
#!/bin/sh
echo "xbps-install $*" >> "$STUB_LOG"
[ "$3" != -S ] || exit 0
[ "$4" != font-nosuch ] || exit 2
mkdir -p "$STUB_DB/$4"
echo "/usr/share/fonts/TTF/$4.ttf" > "$STUB_DB/$4/files"
EOF
cat > "$stub/xbps-remove" <<'EOF'
#!/bin/sh
echo "xbps-remove $*" >> "$STUB_LOG"
rm -rf "${STUB_DB:?}/$4"
EOF
chmod 0755 "$stub"/*
export PATH="$stub:$PATH" STUB_LOG="$t/calls" STUB_DB="$t/db"

# pkg <name> <file>...
pkg() {
    mkdir -p "$STUB_DB/$1"
    _p=$1
    shift
    printf '%s\n' "$@" > "$STUB_DB/$_p/files"
}

# --- fake deployment ---------------------------------------------------------
# new_root: a fresh $r, keep directory $k, package database and call log.
new_root() {
    r=$t/root
    k=$t/keep.d
    rm -rf "$r" "$k" "$STUB_DB" "$STUB_LOG" "$t/log" "$t/out"
    : > "$STUB_LOG"
    mkdir -p "$k" "$r/etc/default" "$r/etc/fonts" "$r/dev" "$r/proc" \
        "$r/usr/bin" "$r/usr/share/i18n/charmaps" "$r/usr/share/xbps-db" "$r/var"
    : > "$r/usr/share/i18n/charmaps/UTF-8.gz"
    : > "$r/usr/share/i18n/charmaps/ISO-8859-1.gz"
    : > "$r/usr/share/i18n/charmaps/ISO-8859-15.gz"
    cat > "$r/etc/default/libc-locales" <<'EOF'
# This file names the list of locales to be built.
# Lines starting with # are ignored
#C.UTF-8 UTF-8
#ca_ES.UTF-8@valencia UTF-8
#de_DE.UTF-8 UTF-8
#de_DE ISO-8859-1
#de_DE@euro ISO-8859-15
en_US.UTF-8 UTF-8
#es_ES.UTF-8 UTF-8
#fr_FR.UTF-8 UTF-8
EOF
    printf 'LANG=en_US.UTF-8\nLC_COLLATE=C\n' > "$r/etc/locale.conf"
    printf '#KEYMAP="es"\nKEYMAP=us\nHARDWARECLOCK="UTC"\n' > "$r/etc/rc.conf"
    mkdir -p "$r/etc/mango"
    printf 'xkb_rules_layout=us\n # xkb_rules_layout=fr\n  xkb_rules_variant = intl\nrepeat_rate=25\n\nexec_once = noctalia' \
        > "$r/etc/mango/config.conf"

    for l in de de_DE de@hebrew en en_GB es fr pt_BR; do
        mkdir -p "$r/usr/share/locale/$l/LC_MESSAGES"
        : > "$r/usr/share/locale/$l/LC_MESSAGES/x.mo"
    done
    : > "$r/usr/share/locale/locale.alias"

    m=$r/usr/share/kbd/keymaps
    mkdir -p "$m/i386/qwerty" "$m/i386/qwertz" "$m/i386/include" \
        "$m/include" "$m/mac/all"
    : > "$m/include/linux.inc"
    : > "$m/i386/include/qwertz-layout.map.gz"
    echo 'include "linux-keys-bare"' | gzip > "$m/i386/qwerty/us.map.gz"
    printf 'include "qwertz-layout"\ninclude "base-de"\n' |
        gzip > "$m/i386/qwertz/de-latin1.map.gz"
    echo 'include "base-de2.map"' | gzip > "$m/i386/qwertz/base-de.map.gz"
    : | gzip > "$m/i386/qwertz/base-de2.map.gz"
    : | gzip > "$m/i386/qwertz/link-target.map.gz"
    ln -s link-target.map.gz "$m/i386/qwertz/linked.map.gz"
    : | gzip > "$m/i386/qwerty/es.map.gz"
    : | gzip > "$m/mac/all/mac-es.map.gz"

    rm -rf "$STUB_DB"
    pkg dejavu-fonts-ttf /usr/share/fonts/TTF/DejaVuSans.ttf
    pkg nerd-fonts-symbols-ttf /usr/share/fonts/TTF/Symbols.ttf
    pkg font-alias /usr/share/fonts/misc/fonts.alias
    pkg font-bitmap /usr/share/fonts/X11/misc/fixed.pcf.gz
    pkg font-old /usr/share/fonts/TTF/Old.ttf '/usr/share/fonts/TTF/Old2.ttf -> Old.ttf' \
        /usr/share/licenses/font-old/LICENSE /etc/fonts/conf.avail/75-old.conf \
        /usr/share/fontconfig/conf.avail/10-old.conf /usr/share/metainfo/old.xml
    pkg font-console /usr/share/fonts/misc/ter.pcf.gz /usr/share/kbd/consolefonts/ter.psf.gz
    pkg licensed /usr/share/licenses/licensed/LICENSE
    pkg font-needed /usr/share/fonts/TTF/Needed.ttf
    echo 'someapp-2.0_1' > "$STUB_DB/font-needed/revdeps"
    pkg font-kept /usr/share/fonts/TTF/Kept.ttf
    pkg someapp /usr/bin/someapp /usr/share/fonts/TTF/app.ttf
    pkg metapkg ''
    : > "$STUB_DB/metapkg/files"   # a package without any file
}

# run [ROOT]: run the tool; sets rc, output in $t/out, log in $t/log.
run() {
    VOID_KEEP_DIR=$k VOID_LOCALIZE_LOG=$t/log \
        $sh "$tool" "${1:-$r}" > "$t/out" 2>&1
    rc=$?
}
status() { # <name> <wanted exit status>
    if [ "$rc" -eq "$2" ]; then ok "$1"; else bad "$1 (exit $rc)"; cat "$t/out"; fi
}

# --- nothing to do -----------------------------------------------------------
new_root
snapshot "$r" > "$t/before"
rmdir "$k"
run
status "no keep directory: exit 0" 0
snapshot "$r" | cmp -s - "$t/before" && ok "no keep directory: root untouched" ||
    bad "no keep directory: root untouched"

mkdir "$k"
run
status "empty keep directory: exit 0" 0
snapshot "$r" | cmp -s - "$t/before" && ok "empty keep directory: root untouched" ||
    bad "empty keep directory: root untouched"

: > "$k/locales"
printf '# only a comment\n\n   \n' > "$k/keymaps"
: > "$k/fonts"
: > "$k/settings"
: > "$k/fonts.conf"
run
status "empty files: exit 0" 0
snapshot "$r" | cmp -s - "$t/before" && ok "empty files: root untouched" ||
    bad "empty files: root untouched"
[ ! -s "$STUB_LOG" ] && ok "empty files: nothing was run" || bad "empty files: nothing was run"

# --- a full run --------------------------------------------------------------
new_root
printf '# comment\nde_DE.UTF-8\n  fr_*  \n' > "$k/locales"
printf 'de-latin1\nlinked\n' > "$k/keymaps"
printf 'font-kept\nfont-new\n' > "$k/fonts"
echo '<fontconfig/>' > "$k/fonts.conf"
cat > "$k/settings" <<'EOF'
# written by the installer
VOID_LOCALE=de_DE.UTF-8
VOID_EXTRA_LOCALES=fr_FR.UTF-8,ca_ES.UTF-8@valencia
VOID_KEYMAP=de-latin1
VOID_XKB_LAYOUT=de,us
VOID_XKB_VARIANT=,
VOID_XKB_OPTIONS=grp:win_space_toggle
EOF
run
status "full run: exit 0" 0
[ "$rc" -eq 0 ] || cat "$STUB_LOG"

c=$STUB_LOG
expect "compiles de_DE" "$c" "chroot $r /usr/bin/localedef -i de_DE -f UTF-8 de_DE.UTF-8"
expect "compiles fr_FR (glob)" "$c" "chroot $r /usr/bin/localedef -i fr_FR -f UTF-8 fr_FR.UTF-8"
expect "compiles en_US (always)" "$c" "chroot $r /usr/bin/localedef -i en_US -f UTF-8 en_US.UTF-8"
expect "compiles the @ variant from settings" "$c" \
    "chroot $r /usr/bin/localedef -i ca_ES@valencia -f UTF-8 ca_ES.UTF-8@valencia"
reject "does not compile es_ES" "$c" "es_ES"
reject "does not compile de_DE ISO" "$c" "ISO-8859"
l=$r/etc/default/libc-locales
expect "libc-locales enables de_DE" "$l" "de_DE.UTF-8 UTF-8"
expect "libc-locales enables fr_FR" "$l" "fr_FR.UTF-8 UTF-8"
expect "libc-locales keeps en_US" "$l" "en_US.UTF-8 UTF-8"
expect "libc-locales leaves es_ES off" "$l" "#es_ES.UTF-8 UTF-8"
expect "libc-locales keeps comments" "$l" "# Lines starting with # are ignored"
expect "locale.conf LANG" "$r/etc/locale.conf" "LANG=de_DE.UTF-8"
reject "old LANG gone" "$r/etc/locale.conf" "en_US"
expect "other locale.conf lines stay" "$r/etc/locale.conf" "LC_COLLATE=C"

s=$r/usr/share/locale
for lang in de de_DE de@hebrew en en_GB fr; do
    has "translations keep $lang" "$s/$lang"
done
gone "translations drop es" "$s/es"
gone "translations drop pt_BR" "$s/pt_BR"
has "locale.alias stays" "$s/locale.alias"

m=$r/usr/share/kbd/keymaps
has "keeps de-latin1" "$m/i386/qwertz/de-latin1.map.gz"
has "keeps us" "$m/i386/qwerty/us.map.gz"
has "keeps the include directory" "$m/i386/include/qwertz-layout.map.gz"
has "keeps the top include directory" "$m/include/linux.inc"
has "keeps an included map" "$m/i386/qwertz/base-de.map.gz"
has "keeps an included map's include" "$m/i386/qwertz/base-de2.map.gz"
has "keeps a symlink's target" "$m/i386/qwertz/link-target.map.gz"
gone "drops es" "$m/i386/qwerty/es.map.gz"
gone "drops empty directories" "$m/mac"
expect "rc.conf KEYMAP" "$r/etc/rc.conf" 'KEYMAP="de-latin1"'
reject "old KEYMAP gone" "$r/etc/rc.conf" "KEYMAP=us"
expect "other rc.conf lines stay" "$r/etc/rc.conf" 'HARDWARECLOCK="UTC"'

x=$r/etc/void/xkb.env
expect "xkb layout" "$x" "XKB_DEFAULT_LAYOUT=de,us"
expect "xkb variant" "$x" "XKB_DEFAULT_VARIANT=,"
expect "xkb options" "$x" "XKB_DEFAULT_OPTIONS=grp:win_space_toggle"

g=$r/etc/mango/config.conf
expect "mango layout" "$g" "xkb_rules_layout=de,us"
expect "mango variant" "$g" "xkb_rules_variant=,"
expect "mango options" "$g" "xkb_rules_options=grp:win_space_toggle"
reject "old mango layout gone" "$g" "xkb_rules_layout=us"
reject "old mango variant gone" "$g" "intl"
expect "mango comments stay" "$g" " # xkb_rules_layout=fr"
expect "other mango lines stay" "$g" "repeat_rate=25"
expect "last mango line stays whole" "$g" "exec_once = noctalia"

expect "refreshes the repositories" "$c" "xbps-install -r $r -S"
expect "installs the missing font" "$c" "xbps-install -r $r -y font-new"
reject "does not reinstall a present font" "$c" "-y font-kept"
expect "removes an unlisted font" "$c" "xbps-remove -r $r -y font-old"
[ "$(grep -c '^xbps-remove' "$c")" -eq 1 ] &&
    ok "removes nothing else (floor, infra, X11, apps, console, needed, no fonts)" ||
    { bad "removes nothing else"; grep '^xbps-remove' "$c"; }
found "logs the needed font" "$t/log" "kept font-needed, needed by someapp-2.0_1"
reject "database link was in place" "$c" "NO DATABASE LINK"
gone "database link removed afterwards" "$r/var/db/xbps"
cmp -s "$k/fonts.conf" "$r/etc/fonts/local.conf" && ok "local.conf installed" ||
    bad "local.conf installed"
expect "mounts /dev" "$c" "mount --bind /dev $r/dev"
expect "unmounts /dev" "$c" "umount $r/dev"
expect "unmounts /proc" "$c" "umount $r/proc"
found "log has the summary" "$t/log" "localize finished"
found "log names the root" "$t/log" " root=$r "
gone "no log inside the deployment" "$r/var/log"

# An existing (absolute) database link is put back as it was.
mkdir -p "$r/var/db"
ln -s /usr/share/xbps-db "$r/var/db/xbps"
run
[ "$(readlink "$r/var/db/xbps")" = /usr/share/xbps-db ] &&
    ok "absolute database link restored" || bad "absolute database link restored"
reject "absolute link was replaced during the run" "$c" "NO DATABASE LINK"
status "second run: exit 0" 0

# --- settings without lists: render, but prune nothing ----------------------
new_root
printf 'VOID_LOCALE=fr_FR.UTF-8\nVOID_KEYMAP=es\n' > "$k/settings"
run
status "settings only: exit 0" 0
expect "settings only: compiles the locale" "$c" \
    "chroot $r /usr/bin/localedef -i fr_FR -f UTF-8 fr_FR.UTF-8"
expect "settings only: locale.conf" "$r/etc/locale.conf" "LANG=fr_FR.UTF-8"
expect "settings only: rc.conf" "$r/etc/rc.conf" 'KEYMAP="es"'
has "settings only: translations stay" "$r/usr/share/locale/es"
has "settings only: keymaps stay" "$r/usr/share/kbd/keymaps/mac/all/mac-es.map.gz"
gone "settings only: no xkb.env" "$r/etc/void/xkb.env"
expect "settings only: mango layout stays" "$r/etc/mango/config.conf" "xkb_rules_layout=us"
reject "settings only: no packages touched" "$c" "xbps"

# --- bad input ---------------------------------------------------------------
new_root
cat > "$k/settings" <<EOF
VOID_LOCALE=\$(touch $t/pwned)
VOID_KEYMAP=us; touch $t/pwned
VOID_XKB_LAYOUT="de"
VOID_XKB_VARIANT=a/b
VOID_XKB_OPTIONS=grp:alt_shift_toggle
PATH=/nonexistent
nonsense
EOF
printf -- '--force\nfoo bar\n' > "$k/fonts"
snapshot "$r/etc" > "$t/before"
VOID_LOCALE=es_ES.UTF-8
export VOID_LOCALE
run
unset VOID_LOCALE
status "bad values: exit 1" 1
gone "settings are not executed" "$t/pwned"
for key in VOID_LOCALE VOID_KEYMAP VOID_XKB_LAYOUT VOID_XKB_VARIANT; do
    found "rejects $key" "$t/log" "rejected $key"
done
found "ignores an unknown key" "$t/log" "unknown key: PATH"
found "ignores a line without =" "$t/log" "without '=': nonsense"
expect "the good value still counts" "$r/etc/void/xkb.env" \
    "XKB_DEFAULT_OPTIONS=grp:alt_shift_toggle"
[ "$(wc -l < "$r/etc/void/xkb.env")" -eq 1 ] && ok "no rejected value written" ||
    bad "no rejected value written"
expect "mango: rejected layout keeps the old one" "$r/etc/mango/config.conf" "xkb_rules_layout=us"
expect "mango: the good value is written" "$r/etc/mango/config.conf" \
    "xkb_rules_options=grp:alt_shift_toggle"
expect "inherited variables are ignored" "$r/etc/locale.conf" "LANG=en_US.UTF-8"
found "rejects bad package names" "$t/log" "not a package name: --force"
reject "bad package names: nothing installed or removed" "$c" "xbps-"

# --- failures are reported and do not stop the other steps -------------------
new_root
printf 'de_DE.UTF-8\n' > "$k/locales"
printf 'no-such-map\n' > "$k/keymaps"
printf 'font-nosuch\nfont-kept\n' > "$k/fonts"
printf 'VOID_LOCALE=de_DE.UTF-8\nVOID_KEYMAP=no-such-map\n' > "$k/settings"
STUB_BAD_LOCALE=de_DE.UTF-8
export STUB_BAD_LOCALE
run
unset STUB_BAD_LOCALE
status "failures: exit 1" 1
found "reports the locale" "$t/log" "could not compile locale de_DE.UTF-8"
expect "locale.conf not pointed at a missing locale" "$r/etc/locale.conf" "LANG=en_US.UTF-8"
has "unmatched keymap list prunes nothing" "$r/usr/share/kbd/keymaps/i386/qwerty/es.map.gz"
expect "rc.conf not pointed at a missing keymap" "$r/etc/rc.conf" "KEYMAP=us"
found "reports the font" "$t/log" "could not install font-nosuch"
expect "still removes unlisted fonts" "$c" "xbps-remove -r $r -y font-old"

new_root
printf 'xx_XX\n' > "$k/locales"
run
status "unmatched locale list: exit 1" 1
has "unmatched locale list keeps translations" "$r/usr/share/locale/es"

new_root
printf 'font-new\n' > "$k/fonts"
rmdir "$r/usr/share/xbps-db"
run
status "no package database: exit 1" 1
reject "no package database: xbps not run" "$c" "xbps-"

new_root
run "$t/nonexistent"
status "missing ROOT: exit 1" 1

ls -d /tmp/void-localize.* >/dev/null 2>&1 && bad "work directories removed" ||
    ok "work directories removed"

# --- void-session exports the keyboard settings ------------------------------
# Take the function out of the script and point it at a scratch file.
sed -n '/^load_xkb_env() {/,/^}/p' "$repo/system_files/usr/bin/void-session" |
    sed "s#/etc/void/xkb.env#$t/xkb.env#g" > "$t/fn.sh"
# shellcheck disable=SC2016  # literal text that must not be executed
printf 'XKB_DEFAULT_LAYOUT=de,us\nXKB_DEFAULT_VARIANT=,\nXKB_DEFAULT_OPTIONS=$(x)\nHOME=/bad\n' \
    > "$t/xkb.env"
# shellcheck disable=SC2016  # expanded by the inner shell
got=$(env -u XKB_DEFAULT_OPTIONS HOME=/good $sh -c \
    '. "$1"; load_xkb_env; env | grep -E "^(XKB_|HOME=)" | sort' sh "$t/fn.sh")
want='HOME=/good
XKB_DEFAULT_LAYOUT=de,us
XKB_DEFAULT_VARIANT=,'
[ "$got" = "$want" ] && ok "void-session exports only valid XKB values" ||
    { bad "void-session exports only valid XKB values"; echo "$got"; }
grep -q '^    load_xkb_env$' "$repo/system_files/usr/bin/void-session" &&
    ok "void-session calls load_xkb_env" || bad "void-session calls load_xkb_env"

rm -rf "$t"
if [ "$failed" -eq 0 ]; then
    echo "LOCALIZE TEST: pass"
else
    echo "LOCALIZE TEST: fail"
    exit 1
fi
