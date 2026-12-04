#!/usr/bin/env bash
# usage: snapdiff.sh <dir> <dir>
#
# Compares two snapshots item by item, apart from the info-* items, and
# shows each item that differs.
# Between snapshots of different configurations, the items in EXPECTED_DIFF
# may differ, and a difference in any other item fails.
. "$(dirname "$0")/lib.sh"
[ $# -eq 2 ] || die "usage: snapdiff.sh <dir> <dir>"
a=$1
b=$2
[ -f "$a/config" ] && [ -f "$b/config" ] || die "both directories must be snapshots"
expected=" "
if [ "$(cat "$a/config")" != "$(cat "$b/config")" ]; then
    expected=" $EXPECTED_DIFF "
fi
status=0
for item in $( (ls "$a" && ls "$b") | sort -u); do
    if [ "$item" = config ] || [[ $item == info-* ]] || cmp -s "$a/$item" "$b/$item"; then
        continue
    fi
    if [[ $expected == *" $item "* ]]; then
        echo "== $item differs, as expected"
    else
        echo "== $item differs, which is not expected"
        status=1
    fi
    diff -uN "$a/$item" "$b/$item" | tail -n +3 || true
done
if [ "$status" -ne 0 ]; then
    die "the snapshots differ in items that should match"
fi
echo "the snapshots match, apart from the expected differences"
