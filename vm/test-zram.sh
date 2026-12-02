#!/bin/sh
# Test-only unit test for the size and override logic in
# system_files/usr/lib/void/zram.sh, run in the container (no VM, no zram
# device touched). Runs under dash when installed, as on Void. Ends with
# "ZRAM TEST: pass" or "ZRAM TEST: fail".
set -u

repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
sh='sh'
command -v dash >/dev/null 2>&1 && sh=dash
echo "shell for the library: $sh"
t=$(mktemp -d /tmp/test-zram.XXXXXX)
trap 'rm -rf "$t"' 0
failed=0

# want <name> <expected> <conf contents or "-" for no file> <MemTotal kB> <function>
want() {
    name=$1 expected=$2 conf=$3 kb=$4 fn=$5
    printf 'MemTotal:       %s kB\nMemFree: 1 kB\n' "$kb" > "$t/meminfo"
    if [ "$conf" = - ]; then rm -f "$t/zram.conf"; else printf '%b' "$conf" > "$t/zram.conf"; fi
    got=$(ZRAM_CONF=$t/zram.conf ZRAM_MEMINFO=$t/meminfo "$sh" -c \
        ". '$repo/system_files/usr/lib/void/zram.sh'; $fn" 2>&1)
    if [ "$got" = "$expected" ]; then
        echo "pass: $name"
    else
        echo "FAIL: $name (wanted '$expected', got '$got')"
        failed=1
    fi
}

# 1 GiB RAM -> 512 MiB; 4 GiB -> 2048; 32 GiB -> capped at 8192.
want "size: 1 GiB RAM"            512  - 1048576 zram_size_mib
want "size: 4 GiB RAM"            2048 - 4194304 zram_size_mib
want "size: 32 GiB RAM capped"    8192 - 33554432 zram_size_mib
want "size: 16 GiB RAM at cap"    8192 - 16777216 zram_size_mib
want "size: odd RAM rounds down"  1942 - 3978000 zram_size_mib
want "size: override honoured"    1000 'size=1000\n' 1048576 zram_size_mib
want "size: override above cap"   16000 'size=16000\n' 1048576 zram_size_mib
want "size: override w/ blanks+CR" 300 '# c\n  size = 300 \r\n' 1048576 zram_size_mib
want "size: last assignment wins" 700 'size=600\nsize=700\n' 1048576 zram_size_mib
want "size: bad override ignored" 512 'size=abc\n' 1048576 zram_size_mib
want "size: zero override ignored" 512 'size=0\n' 1048576 zram_size_mib
# shellcheck disable=SC2016  # the $( ) must stay literal in the conf file
want "size: shell code not run"   512 'size=$(touch /tmp/zram-pwned)\n' 1048576 zram_size_mib
[ ! -e /tmp/zram-pwned ] || { echo "FAIL: override was executed"; failed=1; rm -f /tmp/zram-pwned; }
want "algo: default zstd"         zstd - 1048576 zram_algorithm
want "algo: override"             lz4  'algorithm=lz4\n' 1048576 zram_algorithm
want "algo: bad name -> zstd"     zstd 'algorithm=a;b\n' 1048576 zram_algorithm
want "disabled: no file"          ''   - 1048576 "zram_disabled && echo yes"
want "disabled: yes"              yes  'disabled=yes\n' 1048576 "zram_disabled && echo yes"
want "disabled: other value"      ''   'disabled=no\n' 1048576 "zram_disabled && echo yes"

# disabled=yes must leave zram_setup a no-op that returns 0.
printf 'disabled=yes\n' > "$t/zram.conf"
out=$(ZRAM_CONF=$t/zram.conf "$sh" -c ". '$repo/system_files/usr/lib/void/zram.sh'; zram_setup; echo rc=\$?")
case $out in
    *'disabled by'*rc=0) echo "pass: setup disabled is a no-op" ;;
    *) echo "FAIL: setup disabled ($out)"; failed=1 ;;
esac

if [ "$failed" -eq 0 ]; then echo "ZRAM TEST: pass"; else echo "ZRAM TEST: fail"; exit 1; fi
