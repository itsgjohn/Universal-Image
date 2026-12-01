#!/bin/sh
# Test-only: disk use of this container plus /work, against the cap.
# Prints "BUDGET <used MiB> / <limit MiB>" and fails above the limit.
# Usage: budget.sh [limit-MiB]   (default 9500: the cap is 10 GB in total)
limit=${1:-9500}
root=$(du -xsm / 2>/dev/null | cut -f 1)
work=$(du -sm /work 2>/dev/null | cut -f 1)
used=$((root + work))
echo "BUDGET $used / $limit MiB (container $root, /work $work)"
[ "$used" -le "$limit" ]
