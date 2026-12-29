#!/usr/bin/env bash
# usage: snapshot.sh <config> <dir>
#
# Records the settings of a configuration that is set up, one file per
# item in <dir>, for snapdiff.sh to compare across runs and configurations.
# Items named info-* describe the run and are not compared. The CPU
# frequency and irqbalance items show the host as the caller left it, which
# under run-bench.sh is after set_tuning, and bench-net records its own
# tuning in its results.json.
. "$(dirname "$0")/lib.sh"
need_root
[ $# -eq 2 ] || die "usage: snapshot.sh <config> <dir>"
config=$1
out=$2
dut=$(dut_netdev "$config")
peer=$(netdev_of "$PORT1")
[ -n "$dut" ] && [ -n "$peer" ] || die "set up $config first"
mkdir -p "$out"

# Writes the output of a command to the item's file, which also holds the
# command's errors.
snap() {
    local item=$1
    shift
    "$@" >"$out/$item" 2>&1 || true
}

cpu=/sys/devices/system/cpu
snap kernel uname -srvm
snap cmdline cat /proc/cmdline
snap cpu-model sh -c "grep -m1 'model name' /proc/cpuinfo"
snap cpu-online cat $cpu/online
snap cpu-smt cat $cpu/smt/active
snap cpu-pstate cat $cpu/amd_pstate/status
snap cpu-boost sh -c "grep -H . $cpu/cpufreq/boost $cpu/intel_pstate/no_turbo $cpu/intel_pstate/status"
snap cpu-freq grep -H . $cpu/cpufreq/policy*/{scaling_driver,scaling_governor,scaling_min_freq,scaling_max_freq,energy_performance_preference}
snap cpu-idle grep -H . $cpu/cpu*/cpuidle/state*/{name,disable}
snap mitigations grep -H . $cpu/vulnerabilities/*
snap irqbalance systemctl is-active irqbalance
snap iommu ls /sys/class/iommu
snap port0-iommu-type iommu_type "$PORT0"
snap port1-iommu-type iommu_type "$PORT1"
snap port0-numa cat "$(pci_dir "$PORT0")/numa_node"
snap port0-pcie sh -c "lspci -vv -s $PORT0 | grep -E 'LnkCap:|LnkSta:'"
snap port0-driver driver_of "$PORT0"
snap port1-driver driver_of "$PORT1"
snap dut-name echo "$dut"
snap dut-mtu cat "/sys/class/net/$dut/mtu"
snap peer-mtu cat "/sys/class/net/$peer/mtu"
for opt in i l g c k; do
    snap "dut-ethtool-$opt" ethtool "-$opt" "$dut"
    snap "peer-ethtool-$opt" ethtool "-$opt" "$peer"
done
snap peer-priv-flags ethtool --show-priv-flags "$peer"
snap knobs cat "${KNOBS:-$EVAL_DIR/knobs.env}"
build=
if [ "$config" != native ]; then
    build=$(record_field guest)
fi
if [ -n "$build" ]; then
    snap guest-files sha256sum "$build/linux" "$build/modules.builtin.modinfo" "$build/initramfs/initramfs.cpio"
else
    snap guest-files sha256sum /usr/lib/invirtio/linux /usr/lib/invirtio/modules.builtin.modinfo /usr/lib/invirtio/initramfs.cpio
fi
snap tools sh -c "netperf -V; iperf3 --version | head -n1; ethtool --version; sockperf --version 2>&1 | head -n1"
snap commits sh -c "for d in '$REPO' '$REPO/linux-uml/linux' '$REPO/linux-host/linux'; do
    git -c safe.directory='*' -C \"\$d\" log -1 --format='%h %s' || true
    git -c safe.directory='*' -C \"\$d\" status --porcelain --untracked-files=no
done"
if [ "$config" != native ]; then
    snap dut-features cat "/sys/class/net/$dut/device/features"
    snap guest-record cat "$GUEST_RECORD"
    snap guest-threads service_threads
    snap info-guest-status "$INVIRTIO" status -vv
else
    echo none >"$out/dut-features"
    echo none >"$out/guest-record"
    echo none >"$out/guest-threads"
fi
echo "$config" >"$out/config"
echo "snapshot of $config in $out"
