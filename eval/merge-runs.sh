#!/usr/bin/env bash
# usage: merge-runs.sh <results dir>
#
# Merges the runs.csv of every bench-net run below <results dir>, which
# run-bench.sh lays out as <config>/<job>/<params>/round<n>/, into
# <results dir>/runs.csv with the configuration and round of each run.
. "$(dirname "$0")/lib.sh"
[ $# -eq 1 ] || die "usage: merge-runs.sh <results dir>"
top=${1%/}
out=$top/runs.csv
echo "config,target,job,round,rep,metric,value" >"$out.new"
# The native configuration comes first, and rounds sort by number, so that
# native's first target in round 1 is the first series.
for csv in $(printf '%s\n' "$top"/native/*/*/round*/runs.csv | sort -V) \
    $(printf '%s\n' "$top"/*/*/*/round*/runs.csv | grep -v "^$top/native/" | sort -V); do
    [ -e "$csv" ] || continue
    rel=${csv#"$top"/}
    config=${rel%%/*}
    round=${rel%/runs.csv}
    round=${round##*/round}
    # Each bench-net run is one round of its own, so the round comes from
    # the directory.
    awk -F, -v OFS=, -v config="$config" -v round="$round" \
        'NR > 1 { print config, $2, $1, round, $4, $5, $6 }' "$csv" >>"$out.new"
done
mv "$out.new" "$out"
echo "merged runs in $out"
