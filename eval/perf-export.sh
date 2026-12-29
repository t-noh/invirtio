#!/usr/bin/env bash
# usage: perf-export.sh <dir>...
#
# Exports the perf profiles of bench-net run directories, such as the round
# directories of run-bench.sh, for analysis on another machine. The samples
# of each perf-*.data on the device CPU and on the aux CPU go to
# <data>.cpu<n>.script.gz from perf script, whose messages go to <data>.log,
# and a CPU without samples gets no file. A guest configuration's directory
# also gets guest-linux.nm.gz, the symbol table of the guest that ran, since
# perf names some functions of the UML guest after nearby data symbols. The
# guest is the one in the snapshot's guest record, and the table is written
# only if the binary still has the hash that the snapshot recorded. Perf
# script needs the guest's binary where it ran and the host's kernel
# symbols, so this runs as root on the machine of the run.
. "$(dirname "$0")/lib.sh"
need_root
[ $# -ge 1 ] || die "usage: perf-export.sh <dir>..."
for dir in "$@"; do
    compgen -G "$dir/perf-*.data" >/dev/null || continue
    for data in "$dir"/perf-*.data; do
        for cpu in $DEVICE_CPU $AUX_CPU; do
            out=$data.cpu$cpu.script.gz
            if ! perf script -F comm,tid,cpu,time,period,event,ip,sym,dso --cpu "$cpu" -i "$data" \
                2>>"$data.log" | gzip >"$out.tmp"; then
                rm -f "$out.tmp"
                echo "warning: perf script failed on $data, see $data.log" >&2
                continue
            fi
            if [ "$(gzip -l "$out.tmp" | awk 'NR == 2 { print $2 }')" = 0 ]; then
                rm -f "$out.tmp"
            else
                mv "$out.tmp" "$out"
            fi
        done
    done
    record=$dir/snapshot/guest-record
    if [ -f "$record" ] && [ "$(cat "$record")" != none ]; then
        guest=$(jq -r '.guest // ""' "$record")
        bin=${guest:-/usr/lib/invirtio}/linux
        if grep " $bin\$" "$dir/snapshot/guest-files" | sha256sum -c --status 2>/dev/null; then
            nm -n "$bin" | gzip >"$dir/guest-linux.nm.gz.tmp"
            mv "$dir/guest-linux.nm.gz.tmp" "$dir/guest-linux.nm.gz"
        else
            echo "warning: $bin is not the guest that ran in $dir, so it has no symbol table" >&2
        fi
    fi
done
