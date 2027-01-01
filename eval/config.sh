#!/usr/bin/env bash
# usage: config.sh setup|teardown <config>
#
# Sets up and checks, or tears down, a configuration. In native, port 0 is
# on the host's native driver. In the guest configurations, guest,
# guest-aux, guest-float and guest-unpinned, port 0 is driven by its guest
# and exported to the host's virtio_net. They differ in where the guest's
# helper threads, the launcher and the supervisor run, as guest_variant in
# lib.sh describes, and each has a variant with -idlepoll after its name, whose
# idle guest CPU polls before it sleeps, one with -datapoll, whose backend
# polls the interface and the queues, and one with -b at the end of its
# name, which runs the guest in GUEST_BUILD_B. A guest that is already
# enabled is kept, and the self-check fails if its settings differ from the
# configuration's. Teardown leaves port 0 on the host's native driver.
. "$(dirname "$0")/lib.sh"
need_root
[ $# -eq 2 ] || die "usage: config.sh setup|teardown <config>"
action=$1
config=$2

setup_native() {
    [ -x "$INVIRTIO_TEST" ] || die "$INVIRTIO_TEST is not built, run make -C tools"
    leave_namespaces
    disable_guest
    modprobe "$NATIVE_DRIVER"
    for port in "$PORT0" "$PORT1"; do
        if [ "$(driver_of "$port")" != "$NATIVE_DRIVER" ]; then
            "$INVIRTIO_TEST" unbind "$port"
        fi
    done
}

setup_guest() {
    local args cg pass pid comm ppid
    command -v jq >/dev/null || die "jq is not installed"
    leave_namespaces
    if [ ! -e "$GUEST_RECORD" ]; then
        args=(-y -irq-cpus "$DEVICE_CPU" -args "$(guest_args "$config")")
        if [ -n "$GUEST_MEMORY" ]; then
            args+=(-memory "$GUEST_MEMORY")
        fi
        if [ -n "$OPTIONS" ]; then
            args+=(-options "$OPTIONS")
        fi
        if [ -n "$BUILD" ]; then
            args+=(-guest "$BUILD")
        fi
        "$INVIRTIO" enable "${args[@]}" "$PORT0"
    fi
    case $PLACEMENT in
    guest)
        systemctl set-property --runtime "$GUEST_UNIT" AllowedCPUs="$DEVICE_CPU"
        ;;
    guest-aux | guest-float)
        # The service may use the helper CPUs and the device CPU, since the
        # guest's CPU thread runs on the device CPU, and its other processes
        # move to the helper CPUs.
        systemctl set-property --runtime "$GUEST_UNIT" AllowedCPUs="$HELPER_CPUS,$DEVICE_CPU"
        # The launcher, the supervisor and UML's helper processes, which are
        # children of the UML process with its name, move. A second pass
        # moves threads that the first pass's processes created while it ran.
        cg=/sys/fs/cgroup$(systemctl show -p ControlGroup --value "$GUEST_UNIT")
        for pass in 1 2; do
            for pid in $(find "$cg" -name cgroup.procs -exec cat {} +); do
                comm=$(cat "/proc/$pid/comm" 2>/dev/null) || continue
                ppid=$(awk '$1 == "PPid:" { print $2 }' "/proc/$pid/status" 2>/dev/null) || continue
                case $comm in
                invirtio | invirtio-launch)
                    taskset -a -p -c "$HELPER_CPUS" "$pid" >/dev/null || true
                    ;;
                linux)
                    if [ "$(cat "/proc/$ppid/comm" 2>/dev/null)" = linux ]; then
                        taskset -a -p -c "$HELPER_CPUS" "$pid" >/dev/null || true
                    fi
                    ;;
                esac
            done
        done
        ;;
    guest-unpinned)
        unconfine "$GUEST_UNIT"
        ;;
    esac
}

case $action in
setup)
    if [ "$config" = native ]; then
        setup_native
    else
        guest_variant "$config"
        setup_guest
    fi
    self_check "$config"
    ;;
teardown)
    leave_namespaces
    if [ "$config" != native ]; then
        disable_guest
    fi
    ;;
*)
    die "usage: config.sh setup|teardown <config>"
    ;;
esac
