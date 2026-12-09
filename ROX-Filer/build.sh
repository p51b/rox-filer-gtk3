#!/bin/sh
# Reproducible build helper for rox-filer-gtk3 (Debian forky/sid, GCC 16).
#
# Run inside the build container (rox-build), not on the minimal host:
#     ./build.sh            # incremental
#     ./build.sh -c         # clean rebuild (re-runs configure + make clean)
#     ./build.sh -j 8       # parallel width
#
# GCC 16 promotes K&R/untyped callback pointers (e.g. MenuCB) to errors;
# -Wno-error=incompatible-pointer-types keeps the tree building with the
# upstream sources instead of patch-chasing every callback.
set -e

here=$(cd "$(dirname "$0")" && pwd)     # .../ROX-Filer
src="$here/src"
build="$here/build"

clean=0
jobs=$(nproc 2>/dev/null || echo 2)

while [ $# -gt 0 ]; do
	case $1 in
	-c|--clean) clean=1 ;;
	-j) shift; jobs=$1 ;;
	-j*) jobs=${1#-j} ;;
	*) echo "usage: $0 [-c|--clean] [-j N]" >&2; exit 2 ;;
	esac
	shift
done

mkdir -p "$build"

# 1. src/configure is generated from configure.in; keep it if it exists.
if [ ! -x "$src/configure" ]; then
	echo "==> autoconf (src/configure was missing)"
	( cd "$src" && autoconf -W no-obsolete )
fi

# 2. Configure out-of-tree into build/ (same layout as the original build).
if [ "$clean" = 1 ] || [ ! -f "$build/Makefile" ]; then
	echo "==> configure"
	( cd "$build" && "$src/configure" )
fi

if [ "$clean" = 1 ]; then
	echo "==> make clean"
	make -C "$build" clean
fi

# 3. Build. Override CFLAGS wholesale: the Makefile's CFLAGS is replaced,
#    so the flags below must stay complete (includes + pkg-config).
cflags="-I. -I$src -DHAVE_CONFIG_H -g -O2 -Wall -Wmissing-prototypes"
cflags="$cflags -Wno-error=incompatible-pointer-types"
cflags="$cflags $(pkg-config --cflags gtk+-3.0 libxml-2.0 gio-unix-2.0 sm ice)"

echo "==> make -j$jobs"
make -C "$build" -j"$jobs" CFLAGS="$cflags"

echo "==> built:"
ls -l "$here/ROX-Filer" "$here/ROX-Filer.dbg"
