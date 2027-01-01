# Helpers that the evaluation scripts source. KNOBS names another knobs
# file in place of knobs.env.

set -euo pipefail

EVAL_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$EVAL_DIR/.." && pwd)
# shellcheck source=knobs.env
. "${KNOBS:-$EVAL_DIR/knobs.env}"

# The name that invirtio enable gives port 0's device, such as net-05-00-0.
GUEST_NAME=net-$(echo "${PORT0#0000:}" | tr ':.' '--')
GUEST_RECORD=/run/invirtio/devices/$GUEST_NAME.json
GUEST_UNIT=invirtio@$GUEST_NAME.service

# The namespaces that bench-net and test-net move the ports into.
BENCH_NAMESPACES="vnet-bench vnet-peer"

die() {
    echo "$(basename "$0"): $*" >&2
    exit 1
}

need_root() {
    [ "$(id -u)" -eq 0 ] || die "must run as root"
}

pci_dir() {
    echo "/sys/bus/pci/devices/$1"
}

# Prints a PCI device's driver, or none.
driver_of() {
    local link
    if link=$(readlink "$(pci_dir "$1")/driver"); then
        basename "$link"
    else
        echo none
    fi
}

# Prints the first entry of a glob, or nothing if it matches nothing.
first() {
    [ -e "$1" ] && basename "$1"
    return 0
}

# Prints a PCI device's network interface, or nothing.
netdev_of() {
    first "$(pci_dir "$1")"/net/*
}

# Prints the host's virtio_net interface of the guest's device, or nothing.
guest_netdev() {
    first /sys/bus/vdpa/devices/"$GUEST_NAME"/virtio*/net/*
}

# Prints the interface that the workloads use in a configuration.
dut_netdev() {
    case $1 in
    native) netdev_of "$PORT0" ;;
    guest*) guest_netdev ;;
    *) die "unknown configuration $1" ;;
    esac
}

iommu_type() {
    cat "$(pci_dir "$1")/iommu_group/type" 2>/dev/null || echo none
}

# Removes a CPU confinement that set-property --runtime gave a service, both
# from the running service and from the runtime drop-in that holds it, and
# leaves the service's other drop-ins alone.
unconfine() {
    systemctl set-property --runtime "$1" AllowedCPUs= >/dev/null 2>&1 || true
    if [ -e "/run/systemd/system.control/$1.d/50-AllowedCPUs.conf" ]; then
        rm -f "/run/systemd/system.control/$1.d/50-AllowedCPUs.conf"
        systemctl daemon-reload || true
    fi
}

# Disables port 0's guest if it is enabled, and removes the CPU
# confinement that config.sh gave its service.
disable_guest() {
    if [ -e "$GUEST_RECORD" ]; then
        "$INVIRTIO" disable -y "$GUEST_NAME"
    fi
    unconfine "$GUEST_UNIT"
}

CPUFREQ=/sys/devices/system/cpu/cpufreq
PSTATE_STATUS=/sys/devices/system/cpu/amd_pstate/status

# Saves the amd-pstate mode, the governor and energy-performance preference
# of every online policy, and boost into the file $1, in the order that
# restore_tuning sets them back: the mode first, since changing it resets
# the governors.
save_tuning() {
    local p
    : >"$1"
    if [ -e "$PSTATE_STATUS" ]; then
        echo "$PSTATE_STATUS $(cat "$PSTATE_STATUS")" >>"$1"
    fi
    for p in "$CPUFREQ"/policy*; do
        if [ -n "$(cat "$p/scaling_governor" 2>/dev/null)" ]; then
            echo "$p/scaling_governor $(cat "$p/scaling_governor")" >>"$1"
            # The preference is restored after the governor, which resets it.
            if [ -e "$p/energy_performance_preference" ]; then
                echo "$p/energy_performance_preference $(cat "$p/energy_performance_preference")" >>"$1"
            fi
        fi
    done
    echo "$CPUFREQ/boost $(cat "$CPUFREQ/boost")" >>"$1"
}

# Sets back what save_tuning saved in the file $1.
restore_tuning() {
    local file value
    while read -r file value; do
        if [ "$file" = "$PSTATE_STATUS" ] && [ "$(cat "$file")" = "$value" ]; then
            continue
        fi
        echo "$value" 2>/dev/null >"$file" || true
    done <"$1"
}

# Puts amd-pstate in PSTATE_MODE if it is set, every online policy on the
# performance governor, and boost off, as bench-net tunes the host.
set_tuning() {
    local p
    if [ -n "$PSTATE_MODE" ] && [ "$(cat "$PSTATE_STATUS")" != "$PSTATE_MODE" ]; then
        echo "$PSTATE_MODE" >"$PSTATE_STATUS"
    fi
    for p in "$CPUFREQ"/policy*; do
        if [ -n "$(cat "$p/scaling_governor" 2>/dev/null)" ]; then
            echo performance >"$p/scaling_governor"
        fi
    done
    echo 0 >"$CPUFREQ/boost"
}

# Prints, in GHz, the cycles per second that the device CPU runs over 5 s,
# or while a busy loop runs on it with "busy" as $1, or nothing if perf
# counts no cycles. The loop ends by itself after 8 s and holds no standard
# output, so that an interrupted caller is not left waiting for it.
device_clock() {
    local cycles spin=
    if [ "${1:-}" = busy ]; then
        timeout 8 taskset -c "$DEVICE_CPU" sh -c 'while :; do :; done' >/dev/null &
        spin=$!
        sleep 1
    fi
    cycles=$(perf stat -x, -C "$DEVICE_CPU" -e cycles -- sleep 5 2>&1 | awk -F, '$3 == "cycles" { print $1 }' || true)
    if [ -n "$spin" ]; then
        kill "$spin" 2>/dev/null || true
        wait "$spin" 2>/dev/null || true
    fi
    if [[ $cycles =~ ^[0-9]+$ ]]; then
        awk -v c="$cycles" 'BEGIN { printf "%.2f", c / 5e9 }'
    fi
}

# Kills the processes in the namespaces that a killed benchmark left and
# deletes the namespaces, which returns the ports in them to the host.
leave_namespaces() {
    local ns pids
    for ns in $BENCH_NAMESPACES; do
        pids=$(ip netns pids "$ns" 2>/dev/null || true)
        if [ -n "$pids" ]; then
            kill $pids 2>/dev/null || true
            sleep 1
            kill -9 $pids 2>/dev/null || true
        fi
        ip netns del "$ns" 2>/dev/null || true
    done
}

# Brings two interfaces up if they are down, waits up to 10 s for both to
# have carrier, prints the speed of each in Mb/s, and sets back those that
# were down.
link_speeds() {
    local net down=() i
    for net in "$@"; do
        if (($(cat "/sys/class/net/$net/flags") & 1)); then
            continue
        fi
        down+=("$net")
        ip link set dev "$net" up || true
    done
    for i in $(seq 100); do
        if [ "$(cat "/sys/class/net/$1/carrier" 2>/dev/null)" = 1 ] &&
            [ "$(cat "/sys/class/net/$2/carrier" 2>/dev/null)" = 1 ]; then
            break
        fi
        sleep 0.1
    done
    for net in "$@"; do
        cat "/sys/class/net/$net/speed" 2>/dev/null || echo unknown
    done
    for net in "${down[@]}"; do
        ip link set dev "$net" down || true
    done
}

FAILED=0

# Runs a test command and reports it as passed or failed under a
# description. A failure sets FAILED.
check() {
    local what=$1
    shift
    if "$@"; then
        echo "ok    $what"
    else
        echo "FAIL  $what"
        FAILED=1
    fi
}

# Prints a field of the guest's record, with lists joined by spaces.
record_field() {
    jq -r ".$1 // \"\" | if type == \"array\" then join(\" \") else . end" "$GUEST_RECORD"
}

# Sets, for a guest configuration, PLACEMENT, its name without -idlepoll,
# -datapoll and -b, HELPER_CPUS, the CPUs of the guest's helper threads and
# of the service's other processes, AUX_CPUS, the CPUs that bench-net
# records as cpu_aux, POLL_ARGS, OPTIONS and BUILD. The guest's CPU and its
# user-space stubs always run on the device CPU. In guest the rest of the
# service runs there too, in guest-aux it runs on AUX_CPU, in guest-float
# on every online CPU but the device CPU and the far end's and their SMT
# siblings, where the host's scheduler places it among the other work, and
# guest-unpinned leaves it as invirtio enable does. A configuration with
# -idlepoll after its name, such as guest-aux-idlepoll, places the same way,
# and POLL_ARGS gives its guest idle_poll=IDLE_POLL, so that its idle guest
# CPU polls for interrupts for that many microseconds before it sleeps. One
# with -datapoll, such as guest-aux-datapoll, adds busy_poll=BUSY_POLL to
# the backend's options, so that the backend polls the interface and the
# queues until it finds no work for that many microseconds. The variants
# combine in the order of guest-aux-idlepoll-datapoll-b. OPTIONS are the
# backend's options, GUEST_OPTIONS and those of the variant, separated by
# commas. BUILD is the build directory of the guest that runs, GUEST_BUILD_B
# for a configuration with -b at the end of its name, such as
# guest-aux-idlepoll-b, and GUEST_BUILD otherwise, where empty is the
# installed guest.
guest_variant() {
    local name=${1%-b}
    BUILD=${GUEST_BUILD:-}
    if [ "$name" != "$1" ]; then
        [ -n "${GUEST_BUILD_B:-}" ] || die "$1 needs GUEST_BUILD_B"
        BUILD=$GUEST_BUILD_B
    fi
    if [ -n "$BUILD" ]; then
        BUILD=$(realpath -e "$BUILD") || die "the guest build of $1 does not exist"
    fi
    OPTIONS=$GUEST_OPTIONS
    if [ "${name%-datapoll}" != "$name" ]; then
        name=${name%-datapoll}
        OPTIONS=${OPTIONS:+$OPTIONS,}busy_poll=$BUSY_POLL
    fi
    PLACEMENT=${name%-idlepoll}
    POLL_ARGS=
    if [ "$PLACEMENT" != "$name" ]; then
        POLL_ARGS=idle_poll=$IDLE_POLL
    fi
    case $PLACEMENT in
    guest) HELPER_CPUS=$DEVICE_CPU AUX_CPUS= ;;
    guest-aux) HELPER_CPUS=$AUX_CPU AUX_CPUS=$AUX_CPU ;;
    guest-float) HELPER_CPUS=$(cpus_except $(siblings "$DEVICE_CPU,$PEER_CPUS")) AUX_CPUS= ;;
    guest-unpinned) HELPER_CPUS= AUX_CPUS= ;;
    *) die "unknown configuration $1" ;;
    esac
}

# Prints the given CPU list's CPUs with their online SMT siblings, as lists
# separated by spaces.
siblings() {
    local cpu
    for cpu in $(tr ',' ' ' <<<"$1"); do
        if [[ $cpu == *-* ]]; then
            siblings "$(seq -s, "${cpu%-*}" "${cpu#*-}")"
        else
            echo "$cpu"
            cat "/sys/devices/system/cpu/cpu$cpu/topology/thread_siblings_list" 2>/dev/null || true
        fi
    done | tr '\n' ' '
}

# Prints the online CPUs that none of the given CPU lists names, in the
# kernel's list format, such as 0-3,5-7,14-15.
cpus_except() {
    awk -v online="$(cat /sys/devices/system/cpu/online)" -v except="$*" '
        function add(list, set,   n, parts, i, r, c) {
            n = split(list, parts, ",")
            for (i = 1; i <= n; i++) {
                if (split(parts[i], r, "-") == 2) {
                    for (c = r[1] + 0; c <= r[2] + 0; c++)
                        set[c] = 1
                } else if (parts[i] != "") {
                    set[parts[i] + 0] = 1
                }
            }
        }
        BEGIN {
            add(online, on)
            gsub(/ +/, ",", except)
            add(except, ex)
            out = ""
            for (c = 0; c <= 4096; c++) {
                if ((c in on) && !(c in ex)) {
                    if (start == "")
                        start = c
                    last = c
                } else if (start != "") {
                    out = out (out == "" ? "" : ",") (start == last ? start : start "-" last)
                    start = ""
                }
            }
            print out
        }'
}

# The guest arguments that config.sh enables a guest configuration with,
# separated by single spaces as the record holds them.
guest_args() {
    local extra
    guest_variant "$1"
    read -ra extra <<<"$GUEST_ARGS"
    echo cpu_pin="$DEVICE_CPU" ${HELPER_CPUS:+helper_pin="$HELPER_CPUS"} $POLL_ARGS "${extra[@]}"
}

# Prints, for each thread in the guest's service, its role and the CPUs that
# it may run on, one distinct pair per line, or nothing without the
# service. The role is vcpu for the main thread of the UML process, which
# runs guest CPU 0, stub for the guest's user-space processes, and other for
# the rest: UML's helper threads and processes, the launcher and the
# supervisor. UML's helper processes share its name, and it is their parent.
service_threads() {
    local cg tid status ppid parent
    cg=/sys/fs/cgroup$(systemctl show -p ControlGroup --value "$GUEST_UNIT" 2>/dev/null || true)
    if [ "$cg" = /sys/fs/cgroup ] || [ ! -d "$cg" ]; then
        return 0
    fi
    find "$cg" -name cgroup.threads -exec cat {} + | while read -r tid; do
        # A thread that exits while it is read is left out.
        status=$(cat "/proc/$tid/status" 2>/dev/null) || continue
        ppid=$(awk '$1 == "PPid:" { print $2 }' <<<"$status")
        parent=$(cat "/proc/$ppid/comm" 2>/dev/null || true)
        awk -v tid="$tid" -v parent="$parent" -F'\t' '
            $1 == "Name:" { name = $2 }
            $1 == "Tgid:" { tgid = $2 }
            $1 == "Cpus_allowed_list:" { cpus = $2 }
            END {
                if (cpus == "")
                    exit
                role = "other"
                if (name == "uml-userspace")
                    role = "stub"
                else if (name == "linux" && tgid == tid && parent != "linux")
                    role = "vcpu"
                print role, cpus
            }' <<<"$status"
    done | sort -u
}

# Succeeds if the guest's service has a vcpu thread and every thread of each
# role may run only on that role's CPUs: the device CPU for vcpu and stub,
# and HELPER_CPUS, if set, for other.
service_placed() {
    local threads
    threads=$(service_threads)
    grep -q '^vcpu ' <<<"$threads" &&
        awk -v dev="$DEVICE_CPU" -v helper="$HELPER_CPUS" '
            ($1 == "vcpu" || $1 == "stub") && $2 != dev { bad = 1 }
            $1 == "other" && helper != "" && $2 != helper { bad = 1 }
            END { exit bad }' <<<"$threads"
}

# Checks that a configuration is set up as the knobs say, and that its
# workload interface has a link at the expected speed. Fails if any check
# fails.
self_check() {
    local config=$1 want dut peer type speeds i
    case $config in
    native) want=$NATIVE_DRIVER ;;
    guest*) want=vfio-pci ;;
    *) die "unknown configuration $config" ;;
    esac
    echo "self-check of $config"
    check "port 0 $PORT0 is on $want" [ "$(driver_of "$PORT0")" = "$want" ]
    check "port 1 $PORT1 is on $NATIVE_DRIVER" [ "$(driver_of "$PORT1")" = "$NATIVE_DRIVER" ]
    type=$(iommu_type "$PORT0")
    check "the IOMMU is on, and port 0's group has type $type" test -n "$(ls /sys/class/iommu)"
    if [ -n "$EXPECT_IOMMU_TYPE" ]; then
        check "port 0's IOMMU type is $EXPECT_IOMMU_TYPE" [ "$type" = "$EXPECT_IOMMU_TYPE" ]
    fi
    if [ "$config" != native ]; then
        guest_variant "$config"
        check "the guest $GUEST_NAME is enabled" test -e "$GUEST_RECORD"
        check "its service is active" systemctl is-active --quiet "$GUEST_UNIT"
        check "its device is on the vDPA bus" test -e "/sys/bus/vdpa/devices/$GUEST_NAME"
        if [ -e "$GUEST_RECORD" ]; then
            check "its interrupts go to CPU $DEVICE_CPU" [ "$(record_field irq_cpus)" = "$DEVICE_CPU" ]
            check "its arguments are $(guest_args "$config")" [ "$(record_field args)" = "$(guest_args "$config")" ]
            check "its memory is ${GUEST_MEMORY:-the default}" [ "$(record_field memory)" = "$GUEST_MEMORY" ]
            check "its options are ${OPTIONS:-none}" [ "$(record_field options)" = "${OPTIONS//,/ }" ]
            check "its guest is ${BUILD:-the installed one}" [ "$(record_field guest)" = "$BUILD" ]
        fi
        check "its CPU thread and stubs run on CPU $DEVICE_CPU, and its other threads on ${HELPER_CPUS:-any CPU}" service_placed
    else
        check "no guest is enabled for port 0" test ! -e "$GUEST_RECORD"
    fi
    # Interfaces return from deleted namespaces and get their udev names
    # some time after the scripts that set the configuration up exit.
    udevadm settle
    for i in $(seq 100); do
        dut=$(dut_netdev "$config")
        peer=$(netdev_of "$PORT1")
        if [ -n "$dut" ] && [ -n "$peer" ]; then
            break
        fi
        sleep 0.1
    done
    check "the workload interface is ${dut:-missing}" test -n "$dut"
    check "port 1's interface is ${peer:-missing}" test -n "$peer"
    if [ -n "$dut" ] && [ -n "$peer" ]; then
        mapfile -t speeds < <(link_speeds "$dut" "$peer")
        check "$dut has a link at ${speeds[0]:-unknown} Mb/s" [ "${speeds[0]:-}" = "$EXPECT_SPEED" ]
        check "$peer has a link at ${speeds[1]:-unknown} Mb/s" [ "${speeds[1]:-}" = "$EXPECT_SPEED" ]
    fi
    if [ "$FAILED" -ne 0 ]; then
        die "the self-check of $config failed"
    fi
    echo "$config is ready, with workload interface $dut"
}
