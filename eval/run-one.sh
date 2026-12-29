#!/usr/bin/env bash
# usage: run-one.sh <config> <round> <dir> <top>
#
# Runs one configuration in one round of run-bench.sh: sets it up, snapshots
# it into <dir>/snapshot, compares the snapshot with the first one of the
# configuration and, once, with native's first, runs bench-net into <dir>, and
# tears the configuration down. With RUN_PERF, bench-net also profiles the
# device CPU, and the aux CPU where the configuration has one, during the
# jobs that it names, and once the guest has exited, which perf needs to
# find its symbols, each profile gets its reports and perf-export.sh exports
# it.
# <top> is the run's results directory. It fails, and leaves the
# configuration up, at the first step that fails.
. "$(dirname "$0")/lib.sh"
need_root
[ $# -eq 4 ] || die "usage: run-one.sh <config> <round> <dir> <top>"
config=$1
round=$2
dir=$3
top=$4
mkdir -p "$dir"

"$EVAL_DIR/config.sh" setup "$config" | tee "$dir/self-check.txt"
"$EVAL_DIR/snapshot.sh" "$config" "$dir/snapshot"
rel=${dir#"$top/$config/"}
first=$(ls -d "$top/$config/${rel%/round*}"/round*/snapshot | sort -V | head -n1)
"$EVAL_DIR/snapdiff.sh" "$first" "$dir/snapshot"
base=$(ls -d "$top/native/${rel%/round*}"/round*/snapshot 2>/dev/null | sort -V | head -n1 || true)
# The comparison's file is kept only once it passes, so that a
# configuration that failed it is compared again in the next round.
if [ "$config" != native ] && [ -n "$base" ] && [ ! -e "$top/snapdiff-native-$config.txt" ]; then
    "$EVAL_DIR/snapdiff.sh" "$base" "$dir/snapshot" | tee "$top/snapdiff-native-$config.txt.new"
    mv "$top/snapdiff-native-$config.txt.new" "$top/snapdiff-native-$config.txt"
fi

read -ra extra <<<"$RUN_ARGS"
if [ -n "$RUN_PERF" ]; then
    extra+=(-perf "$RUN_PERF")
fi
if [ "$config" = native ]; then
    read -ra targets <<<"$NATIVE_TARGETS"
    if ((round % 2 == 0)); then
        mapfile -t targets < <(printf '%s\n' "${targets[@]}" | tac)
    fi
else
    read -ra targets <<<"$GUEST_TARGETS"
    guest_variant "$config"
    if [ -n "$AUX_CPUS" ]; then
        extra+=(-aux-cpus "$AUX_CPUS")
    fi
fi
# The interrupts and the idle states of every CPU, before and after the
# run, show what else ran on the sets' CPUs and how much of their idle time
# the kernel spent polling.
cp /proc/interrupts "$dir/interrupts-before"
grep -H . /sys/devices/system/cpu/cpu*/cpuidle/state*/{name,usage,time} >"$dir/cpuidle-before" || true
"$INVIRTIO_TEST" bench-net -jobs "$RUN_JOBS" -rounds 1 -reps "$RUN_REPS" -time "$RUN_TIME" -omit "$RUN_WARMUP" \
    -app-cpus "$APP_CPUS" -device-cpu "$DEVICE_CPU" -peer-cpus "$PEER_CPUS" "${extra[@]}" -count \
    -out "$dir" "${targets[@]}"
cp /proc/interrupts "$dir/interrupts-after"
grep -H . /sys/devices/system/cpu/cpu*/cpuidle/state*/{name,usage,time} >"$dir/cpuidle-after" || true
# bench-net records the governor and boost that it read after tuning.
governor=$(jq -r .env.scaling_governor "$dir/results.json")
boost=$(jq -r .env.boost "$dir/results.json")
[ "$governor" = performance ] && [ "$boost" = 0 ] ||
    die "bench-net ran with governor $governor and boost $boost"

"$EVAL_DIR/config.sh" teardown "$config"

if [ -n "$RUN_PERF" ] && ! compgen -G "$dir/perf-*.data" >/dev/null; then
    echo "warning: RUN_PERF=$RUN_PERF matched no job of $config"
elif [ -n "$RUN_PERF" ]; then
    "$INVIRTIO_TEST" bench-perf-report "$dir"
    "$EVAL_DIR/perf-export.sh" "$dir" || echo "warning: perf-export.sh failed on $dir"
fi
