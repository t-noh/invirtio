#!/usr/bin/env bash
# usage: run-bench.sh
#
# Runs bench-net's jobs that RUN_JOBS selects on each configuration of
# RUN_CONFIGS for RUN_ROUNDS rounds, each configuration in each round with
# run-one.sh. The order of the configurations rotates each round, and every
# other round reverses native's targets. A configuration that fails in a
# round is torn down, listed in failures.txt, and the run goes on. A file
# named stop in the results directory ends the run after the configuration
# that is running. For the whole run, the host is tuned with set_tuning in
# lib.sh, SMT is off if SMT says so, and other InvirtIO guests are confined
# to OTHER_GUEST_CPUS, and all are restored at the end. The run stops before
# its first round unless the device CPU's busy clock is near its limit.
# The results go to $RESULTS/<date>/<config>/<jobs>/<params>/round<n>/, and
# all runs are merged into $RESULTS/<date>/runs.csv.
. "$(dirname "$0")/lib.sh"
need_root
[ -x "$INVIRTIO_TEST" ] || die "$INVIRTIO_TEST is not built, run make -C tools"
command -v perf >/dev/null || die "perf is not installed"
read -ra configs <<<"$RUN_CONFIGS"
[ "${configs[0]}" = native ] || die "RUN_CONFIGS must start with native, the baseline"

top=$RESULTS/$(date +%Y%m%d-%H%M%S)
tuning_saved=
params=time$RUN_TIME-warmup$RUN_WARMUP-reps$RUN_REPS
jobs=${RUN_JOBS:-all}
mkdir -p "$top"
current=
smt_saved=
others=()

teardown() {
    "$EVAL_DIR/config.sh" teardown "$1" || true
}

# Tears down the configuration that an interruption stopped, and restores
# what the run changed for its duration. SMT comes back before the other
# guests are released, so that tasks pinned to sibling CPUs get their
# pinning back.
on_exit() {
    local unit
    if [ -n "$current" ]; then
        teardown "$current"
    fi
    if [ -n "$smt_saved" ]; then
        echo "$smt_saved" >/sys/devices/system/cpu/smt/control || true
    fi
    if [ -n "$tuning_saved" ]; then
        restore_tuning "$tuning_saved"
        rm -f "$tuning_saved"
    fi
    for unit in "${others[@]}"; do
        unconfine "$unit"
    done
}
trap on_exit EXIT

# Other guests are confined before SMT goes off, so that the kernel keeps
# the pinning of their tasks while their CPUs are offline.
for record in /run/invirtio/devices/*.json; do
    if [ -e "$record" ] && [ "$record" != "$GUEST_RECORD" ]; then
        unit=invirtio@$(basename "$record" .json).service
        others+=("$unit")
        systemctl set-property --runtime "$unit" AllowedCPUs="$OTHER_GUEST_CPUS"
        echo "$unit is confined to CPUs $OTHER_GUEST_CPUS for the run"
    fi
done
# The host is tuned for the whole run before SMT goes off, since the boost
# setting of a sibling CPU that goes offline still counts for its core.
# bench-net tunes it the same way, and restores it to this after each run.
tuning_saved=$(mktemp)
save_tuning "$tuning_saved"
set_tuning
if [ "$SMT" = off ]; then
    smt_saved=$(cat /sys/devices/system/cpu/smt/control)
    echo off >/sys/devices/system/cpu/smt/control
fi
# The busy clock of the device CPU must be measured and lie between 90% and
# 105% of its limit, which a busy loop at a capped clock reaches.
[ -r "$CPUFREQ/policy$DEVICE_CPU/scaling_max_freq" ] || die "CPU $DEVICE_CPU has no frequency policy"
limit=$(awk '{ printf "%.2f", $1 / 1e6 }' "$CPUFREQ/policy$DEVICE_CPU/scaling_max_freq")
clock=$(device_clock busy)
echo "CPU $DEVICE_CPU runs at ${clock:-an unmeasured clock} GHz while busy, with a limit of $limit GHz" | tee "$top/clock.txt"
awk -v c="${clock:-0}" -v l="$limit" 'BEGIN { exit !(c >= l * 0.9 && c <= l * 1.05) }' ||
    die "the busy clock of CPU $DEVICE_CPU, ${clock:-unmeasured}, is not near its limit of $limit GHz"

echo "results in $top, touch $top/stop to end the run after the running configuration"
for round in $(seq "$RUN_ROUNDS"); do
    n=${#configs[@]}
    for i in $(seq 0 $((n - 1))); do
        config=${configs[$(((i + round - 1) % n))]}
        if [ -e "$top/stop" ]; then
            break 2
        fi
        echo "== round $round: $config ($(date +%H:%M:%S))"
        current=$config
        dir=$top/$config/$jobs/$params/round$round
        if ! "$EVAL_DIR/run-one.sh" "$config" "$round" "$dir" "$top"; then
            echo "round $round: $config failed" | tee -a "$top/failures.txt"
            teardown "$config"
            # The renamed directory is left out of the merge and of the
            # comparisons with the first snapshot.
            if [ -d "$dir" ]; then
                mv "$dir" "${dir%/*}/failed-round$round"
            fi
        fi
        current=
    done
done

"$EVAL_DIR/merge-runs.sh" "$top"
