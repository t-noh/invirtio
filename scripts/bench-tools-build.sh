#!/usr/bin/env bash
# Build the load generators of bench-net's application jobs that Debian does
# not package, memtier_benchmark and wrk2, at fixed versions.
#
# usage: bench-tools-build.sh
#
# The sources go to build/bench-tools-src and the binaries to
# build/bench-tools/bin, where bench-net looks for them before PATH. wrk2 is
# built with LuaJIT 2.1 in place of the LuaJIT 2.0 that it bundles, and is
# installed as wrk2, next to Debian's wrk. The build needs a C compiler,
# git, make, autotools, pkg-config, libevent, zlib and OpenSSL (apt install
# build-essential git autoconf automake libtool pkg-config libevent-dev
# zlib1g-dev libssl-dev).

set -euo pipefail

ROOT=$(realpath "$(dirname "$0")/..")
SRC=$ROOT/build/bench-tools-src
OUT=$ROOT/build/bench-tools
MEMTIER_TAG=2.4.4
WRK2_COMMIT=44a94c17d8e6a0bac8559b53da76848e430cb7a7
LUAJIT_COMMIT=b82d612fe6d4d9901e63cb9fb9d7ddd201b03180

mkdir -p "$SRC" "$OUT/bin"

if [ ! -d "$SRC/memtier_benchmark" ]; then
    git clone --depth 1 --branch "$MEMTIER_TAG" \
        https://github.com/RedisLabs/memtier_benchmark.git "$SRC/memtier_benchmark"
fi
if [ "$(git -C "$SRC/memtier_benchmark" describe --tags --exact-match 2>/dev/null)" != "$MEMTIER_TAG" ]; then
    echo "${0##*/}: $SRC/memtier_benchmark is not at $MEMTIER_TAG, remove it to clone it again" >&2
    exit 1
fi
(
    cd "$SRC/memtier_benchmark"
    autoreconf -ivf
    ./configure --disable-tls
    make -j"$(nproc)"
)
# make install would also put a bash completion in the system's directory.
install -m 755 "$SRC/memtier_benchmark/memtier_benchmark" "$OUT/bin/memtier_benchmark"

if [ ! -d "$SRC/wrk2" ]; then
    git clone https://github.com/giltene/wrk2.git "$SRC/wrk2"
    git -C "$SRC/wrk2" checkout -q "$WRK2_COMMIT"
fi
if [ "$(git -C "$SRC/wrk2" rev-parse HEAD)" != "$WRK2_COMMIT" ]; then
    echo "${0##*/}: $SRC/wrk2 is not at $WRK2_COMMIT, remove it to clone it again" >&2
    exit 1
fi
# wrk2 bundles LuaJIT 2.0.3, with which it panicked on the testbed while
# loading its Lua script, so it is built with LuaJIT 2.1 instead, from a
# clean tree so that its embedded bytecode and its library match.
if [ ! -d "$SRC/luajit" ]; then
    git clone https://github.com/LuaJIT/LuaJIT.git "$SRC/luajit"
    git -C "$SRC/luajit" checkout -q "$LUAJIT_COMMIT"
fi
if [ "$(git -C "$SRC/luajit" rev-parse HEAD)" != "$LUAJIT_COMMIT" ]; then
    echo "${0##*/}: $SRC/luajit is not at $LUAJIT_COMMIT, remove it to clone it again" >&2
    exit 1
fi
rm -rf "$SRC/wrk2/deps/luajit"
cp -a "$SRC/luajit" "$SRC/wrk2/deps/luajit"
make -C "$SRC/wrk2" clean
make -C "$SRC/wrk2" -j"$(nproc)"
install -m 755 "$SRC/wrk2/wrk" "$OUT/bin/wrk2"
echo "$WRK2_COMMIT" >"$OUT/wrk2.commit"
echo "$LUAJIT_COMMIT" >"$OUT/luajit.commit"

"$OUT/bin/memtier_benchmark" --version | head -n1
# wrk2 prints its usage after its version and exits with an error.
"$OUT/bin/wrk2" -v | head -n1 || true
