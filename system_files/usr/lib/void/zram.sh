#!/bin/sh
# Library for the zram service (/etc/sv/zram). Sourced by its run script and
# by tests; defines functions only. POSIX sh.
#
# Defaults: size = RAM/2 capped at 8 GiB, zstd, swap priority 100.
# Optional per-machine override file (parsed, never sourced), one key per line:
#   size=<MiB>   algorithm=<name>   disabled=yes
# Lines starting with # are ignored.

ZRAM_CONF=${ZRAM_CONF:-/var/lib/void/zram.conf}
ZRAM_MEMINFO=${ZRAM_MEMINFO:-/proc/meminfo}
ZRAM_MAX_MIB=8192
ZRAM_PRIO=100

zram_log() {
    echo "zram: $*"
}

# zram_conf_get <key>: print the value of <key> from the override file, last
# assignment wins. Prints nothing if the file or key is missing.
zram_conf_get() {
    [ -r "$ZRAM_CONF" ] || return 0
    _key=$1
    _val=
    while IFS='=' read -r _k _v || [ -n "$_k" ]; do
        # Strip blanks and a trailing carriage return.
        _k=$(printf '%s' "$_k" | tr -d ' \t\r')
        _v=$(printf '%s' "$_v" | tr -d ' \t\r')
        [ "$_k" = "$_key" ] && _val=$_v
    done < "$ZRAM_CONF"
    printf '%s\n' "$_val"
}

# zram_size_mib: the size to use in MiB: the override if it is a positive
# integer, otherwise RAM/2 capped at ZRAM_MAX_MIB.
zram_size_mib() {
    _size=$(zram_conf_get size)
    case $_size in
        '' | *[!0-9]*) _size= ;;
        *) [ "$_size" -gt 0 ] || _size= ;;
    esac
    if [ -z "$_size" ]; then
        _kb=$(sed -n 's/^MemTotal:[[:space:]]*\([0-9][0-9]*\) kB.*/\1/p' "$ZRAM_MEMINFO")
        [ -n "$_kb" ] || return 1
        _size=$((_kb / 2048))
        [ "$_size" -le "$ZRAM_MAX_MIB" ] || _size=$ZRAM_MAX_MIB
        [ "$_size" -gt 0 ] || _size=1
    fi
    printf '%s\n' "$_size"
}

# zram_algorithm: the override if it looks like an algorithm name, else zstd.
zram_algorithm() {
    _alg=$(zram_conf_get algorithm)
    case $_alg in
        '' | *[!a-z0-9_-]*) _alg=zstd ;;
    esac
    printf '%s\n' "$_alg"
}

# zram_disabled: true if the override file says disabled=yes.
zram_disabled() {
    [ "$(zram_conf_get disabled)" = yes ]
}

# zram_setup: create and enable the swap. Safe to repeat; never fails the
# boot: problems are logged and it returns 0.
zram_setup() {
    if zram_disabled; then
        zram_log "disabled by $ZRAM_CONF"
        return 0
    fi
    if grep -q '^/dev/zram' /proc/swaps 2>/dev/null; then
        zram_log "swap already active, nothing to do"
        return 0
    fi
    if ! command -v zramctl >/dev/null 2>&1; then
        zram_log "zramctl not found, skipping"
        return 0
    fi
    if ! modprobe zram 2>/dev/null && [ ! -d /sys/class/zram-control ] \
        && [ ! -b /dev/zram0 ]; then
        zram_log "zram module not available, skipping"
        return 0
    fi
    _mib=$(zram_size_mib) || { zram_log "cannot read RAM size, skipping"; return 0; }
    _alg=$(zram_algorithm)
    if ! _dev=$(zramctl --find --size "${_mib}M" --algorithm "$_alg" 2>&1); then
        zram_log "zramctl failed ($_dev), skipping"
        return 0
    fi
    if ! mkswap -L zram "$_dev" >/dev/null 2>&1; then
        zram_log "mkswap $_dev failed, skipping"
        zramctl --reset "$_dev" >/dev/null 2>&1
        return 0
    fi
    if ! swapon -p "$ZRAM_PRIO" "$_dev" 2>/dev/null; then
        zram_log "swapon $_dev failed, skipping"
        zramctl --reset "$_dev" >/dev/null 2>&1
        return 0
    fi
    zram_log "$_dev active: ${_mib} MiB, $_alg, priority $ZRAM_PRIO"
    return 0
}
