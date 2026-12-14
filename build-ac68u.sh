#!/bin/bash
# Full RT-AC68U firmware build from the 386.12_x tree in /docker/opt/ac68u-merlin.
# Toolchain comes from the NEW clone via PATH injection; /opt/brcm-arm untouched.
# Self-records PID for the watchdog.
#
# Modes (environment variables):
#   (none)        incremental build: rsync source -> build/ over the existing tree
#   COLD=1        COLD BUILD, repeatable: wipe build/ entirely, then rsync source -> build/
#   SKIP_RSYNC=1  incremental build without rsync (reuse build/ as-is)
#   PKG_SERIAL=1  reference build: packages built one by one (the original serial order).
#                 Combine with COLD=1 for a full serial cold build.
source ~/.bashrc
echo $$ > /tmp/build-ac68u.pid
D=/docker/opt/ac68u-merlin
TC=/docker/opt/ac68u-merlin/am-toolchains/brcm-arm-sdk/hndtools-arm-linux-2.6.36-uclibc-4.5.3

echo "=== [$(date)] pre-flight (COLD=${COLD:-0} SKIP_RSYNC=${SKIP_RSYNC:-0} PKG_SERIAL=${PKG_SERIAL:-0}) ==="
[ -x "$TC/bin/arm-brcm-linux-uclibcgnueabi-gcc" ] || { echo "FATAL: cross gcc missing at $TC/bin"; exit 1; }
[ -d "$TC/arm-brcm-linux-uclibcgnueabi/bin" ] || { echo "FATAL: target bin dir missing"; exit 1; }
"$TC/bin/arm-brcm-linux-uclibcgnueabi-gcc" --version | head -1
df -h /docker | tail -1
if [ "$COLD" = "1" ] && [ "$SKIP_RSYNC" = "1" ]; then
  echo "FATAL: COLD=1 and SKIP_RSYNC=1 are mutually exclusive"; exit 1
fi

if [ "$COLD" = "1" ]; then
  echo "=== [$(date)] COLD=1 -> wiping build/ (repeatable cold build) ==="
  if pgrep -f 'make rt-ac68u' >/dev/null; then echo "FATAL: a build is already running"; exit 1; fi
  avail=$(df -Pk /docker | awk 'NR==2 {print $4}')
  if [ "${avail:-0}" -lt 26214400 ]; then echo "FATAL: less than 25 GB free on /docker (${avail}kB)"; exit 1; fi
  n=0
  while [ -e "$D/build" ] && [ "$n" -lt 3 ]; do
    rm -rf "$D/build" 2>/dev/null
    if [ -e "$D/build" ]; then n=$((n+1)); echo "  wipe attempt $n left something behind; retrying"; sleep 2; fi
  done
  [ -e "$D/build" ] && { echo "FATAL: could not wipe $D/build"; exit 1; }
  sync
  echo "  build/ wiped (a full source copy will be made below)"
fi

echo "=== [$(date)] copy source -> build/ ==="
cd $D || exit 1
if [ "$SKIP_RSYNC" = "1" ]; then
  echo "SKIP_RSYNC=1 -> reuse existing build/ tree"
elif [ "$COLD" = "1" ]; then
  # full copy into the wiped tree: tar pipe is ~2x faster than rsync for a fresh
  # copy of this many small files over NFS (measured 7.9s vs 17.1s for 126 MB)
  mkdir -p build || { echo "FATAL: cannot create $D/build"; exit 1; }
  ( cd asuswrt-merlin.ng && tar -cf - --exclude=./.git . ) | ( cd build && tar -xf - ) \
    || { echo "TAR COPY FAILED rc=$?"; exit 1; }
else
  rsync -aq asuswrt-merlin.ng/ build --exclude .git || { echo "RSYNC FAILED rc=$?"; exit 1; }
fi
echo "=== [$(date)] copy done ==="
# rsync mirrors the source tree over the build copy and thereby breaks three
# things that the serial build relies on. All heals below run ONLY after a
# real rsync (SKIP_RSYNC builds keep their state). In a COLD build (fresh tree)
# most of them find nothing to do; they stay because the same script must also
# serve incremental rsync builds.
#  1. zlib/Makefile: the shipped 100-byte stub ("Please use ./configure first") overwrites
#     the configure-generated Makefile. Deleting stamp-h1 makes make re-run zlib's
#     configure (which regenerates the real Makefile) on this build.
#  2. accel-pptpd .../plugins/Makefile: needs `CC = gcc -std=gnu99` for the host
#     gcc 15 (C23 makes `bool` a keyword; the 4.5.3-era line says plain `gcc`).
#  3. autotools timestamp chains: rsync re-mirrors every source-file mtime to the
#     clone time (same second, random sub-second order), so make may judge
#     aclocal.m4 / configure / Makefile.in out of date and try to REGENERATE them
#     (autoconf 2.61-era files vs the host's new autoconf -> Error 63). Re-order
#     the whole tree strictly (sources < aclocal.m4/config.h.in < configure/aux <
#     Makefile.in < config.status/config.h/stamps < Makefile), 1 s per layer.
if [ "$SKIP_RSYNC" != "1" ]; then
  ZLIB=$D/build/release/src/router/zlib
  if [ -f "$ZLIB/Makefile" ] && grep -q 'Please use \./configure first' "$ZLIB/Makefile" && [ -f "$ZLIB/stamp-h1" ]; then
    rm -f "$ZLIB/stamp-h1"
    echo "=== [$(date)] heal: zlib Makefile was clobbered by rsync -> stamp-h1 removed (configure will re-run)"
  fi
  PPTPD=$D/build/release/src/router/accel-pptpd/pptpd-1.3.3/plugins/Makefile
  if [ -f "$PPTPD" ]; then
    # the shipped line is "CC<TAB>= gcc"; the old space-only pattern never matched
    sed -i -E '1s/^CC[[:space:]]*=[[:space:]]*gcc[[:space:]]*$/CC = gcc -std=gnu99/' "$PPTPD"
  fi
  RTS=$D/build/release/src/router
  cd "$RTS" || exit 1
  find . \( -name configure.ac -o -name '*.am' -o -name acinclude.m4 -o -path '*/m4/*.m4' \) -exec touch {} + 2>/dev/null
  sleep 1
  find . -name aclocal.m4 -exec touch {} + 2>/dev/null
  sleep 1
  find . -name 'config.h.in' -exec touch {} + 2>/dev/null
  sleep 1
  find . \( -name configure -o -name missing -o -name install-sh -o -name depcomp \
    -o -name compile -o -name ltmain.sh -o -name config.guess -o -name config.sub \
    -o -name mkinstalldirs \) -exec touch {} + 2>/dev/null
  sleep 1
  find . -name 'Makefile.in' -exec touch {} + 2>/dev/null
  sleep 1
  find . \( -name 'config.status' -o -name config.h -o -name 'stamp-h*' \) -exec touch {} + 2>/dev/null
  sleep 1
  find . -name 'Makefile' -exec touch {} + 2>/dev/null
  echo "=== [$(date)] heal: autotools timestamp chain re-ordered"
  # 4. libtool consistency: compare the GENERATED libtool script against ITSELF
  #    (its ltmain-derived VERSION vs the macro_version baked in at configure
  #    time). Mismatch makes every link fail with "Version mismatch error"
  #    (observed: libogg). Deleting stamp-h1 makes the router rule's
  #    autoreconf -i -f + configure re-bake the whole chain with the host libtool.
  for lt in */libtool; do
    p=${lt%/libtool}
    sv=$(grep -m1 -oE '^VERSION="?[0-9.]+' "$lt" 2>/dev/null | sed 's/^VERSION=//; s/"//g')
    mv=$(grep -m1 -oE '^macro_version=[0-9.]+' "$lt" 2>/dev/null | cut -d= -f2)
    if [ -n "$sv" ] && [ -n "$mv" ] && [ "$sv" != "$mv" ] && [ -f "$p/stamp-h1" ]; then
      rm -f "$p/stamp-h1"
      echo "=== [$(date)] heal: $p libtool script($sv) != macro($mv) -> stamp-h1 removed (autoreconf will re-run)"
    fi
  done
  # 5. autogen leftovers: some packages have a src/Makefile.in generated by a
  #    NEWER host automake than the shipped configure can substitute (the source
  #    repo has no counterpart, so rsync never repairs it). Observed:
  #    lighttpd-1.4.39 (@LIBUNWIND_CFLAGS@ etc.). Neutralize the unsubstituted
  #    tokens in both the .in (persistent) and the generated Makefile (immediate).
  #    In a COLD build the .in does not exist yet, and autogen.sh regenerates
  #    configure + .in consistently, so this heal is a no-op there.
  LP=$RTS/lighttpd-1.4.39
  if [ -f "$LP/src/Makefile.in" ] && grep -q '@LIBUNWIND_CFLAGS@' "$LP/src/Makefile.in"; then
    sed -i -E 's/@(LIBUNWIND_CFLAGS|LIBUNWIND_LIBS|AM_V|AM_DEFAULT_V|ETAGS|CTAGS|CSCOPE|FILECMD|LT_SYS_LIBRARY_PATH)@//g' \
      "$LP/src/Makefile.in" "$LP/src/Makefile"
    echo "=== [$(date)] heal: lighttpd src/Makefile(.in) unsubstituted @VARS@ neutralized"
  fi
  # report any OTHER configured package whose Makefile still holds @VARS@ that
  # its configure cannot substitute (report only; extend the heal if seen)
  for mk in */Makefile */*/Makefile; do
    [ -f "$mk" ] || continue
    d=${mk%/Makefile}; [ -f "$d/configure" ] || continue
    grep -o -E '@[A-Z][A-Z0-9_]{2,}@' "$mk" 2>/dev/null | sort -u | while IFS= read -r tok; do
      t=${tok#@}; t=${t%@}
      grep -q "$t" "$d/configure" 2>/dev/null || echo "=== [$(date)] heal-scan: $mk holds unsubstituted $tok"
    done
  done
  # 6. NFS-corrupted files (stat fails, name still listed in the directory):
  #    observed with shared/rtconfig.h after an aborted build. Unlink only needs
  #    the directory's write permission; the config phase regenerates the file.
  if ls "$RTS/shared/" 2>/dev/null | grep -q '^rtconfig.h$' && [ ! -r "$RTS/shared/rtconfig.h" ]; then
    rm -f "$RTS/shared/rtconfig.h"
    echo "=== [$(date)] heal: rtconfig.h unreadable (NFS corruption) -> removed (config phase regenerates it)"
  fi
  # 7. lighttpd copy-prebuild expects prebuild/*.so.l at the top level (the
  #    ASUS per-model prebuilts live in prebuild/<MODEL>/*.so). Recreate the
  #    top-level copies when missing, else copy-prebuild fails the build.
  PB=$RTS/lighttpd-1.4.39/prebuild
  if [ -d "$PB/RT-AC68U" ] && ! ls "$PB"/*.so.l >/dev/null 2>&1; then
    for f in "$PB"/RT-AC68U/*.so; do cp -f "$f" "$PB/$(basename "$f").l"; done
    echo "=== [$(date)] heal: lighttpd prebuild/*.so.l recreated from prebuild/RT-AC68U"
  fi
fi

cd $D/build/release/src-rt-6.x.4708 || { echo "FATAL: platform dir missing"; exit 1; }
export LD_LIBRARY_PATH=
export TOOLCHAIN_BASE=
export CMAKE_POLICY_VERSION_MINIMUM=3.5
# Toolchain dirs go LAST: the sysroot bin/ ships unprefixed cross drivers
# (gcc/cc/ld/as/ar) which, if prepended, shadow the host gcc and die with
# "error trying to exec 'cc1'" (the 4.5.3 cc1 lives in $TC/libexec, not ../).
# System dirs go FIRST: ~/.bashrc loads the DevEco SDK whose toolchains dir
# ships a broken `diff` (exit 0 even on missing files) which makes
# config.status's `if diff ...; then unchanged` never write headers
# (the root cause of every "config.h: No such file or directory").
# Also drop stale /opt/brcm-arm entries injected by ~/.bashrc so this build
# is served entirely by the new clone's toolchain.
NEWPATH=$(echo "$PATH" | tr ':' '\n' | grep -v '^/opt/brcm-arm' | paste -sd:)
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:$NEWPATH:$TC/bin:$TC/arm-brcm-linux-uclibcgnueabi/bin"
echo "host gcc : $(command -v gcc) [$(gcc --version | head -1)]"
echo "cross gcc: $(command -v arm-brcm-linux-uclibcgnueabi-gcc)"

# Package build order is controlled inside router/Makefile (wave-based parallel build).
# Do NOT add -j here: the top-level and router graphs are not parallel-safe.
# Set PKG_SERIAL=1 in the environment to get the original serial package build back.
W=/docker/opt/ac68u-merlin/tmp
mkdir -p "$W" || { echo "FATAL: cannot create $W"; exit 1; }
LOG=$W/build-ac68u-$(date +%Y%m%d-%H%M%S)${PKG_SERIAL:+-serial}${COLD:+-cold}.log
echo "$LOG" > /tmp/build-ac68u.logpath
echo "=== [$(date)] make rt-ac68u start (log: $LOG) ==="
# COLD builds also pass PARALLEL_BUILD=-j1: a fresh tree builds every package from
# scratch, and several packages (busybox applet tables, shared/version.h, ...) are
# not safe under the default -j48 internal parallelism. The wave parallelism
# (PKG_JOBS) is what the parallel build is about; PKG_SERIAL=1 gives the reference.
make rt-ac68u HOSTCC='gcc -std=gnu89' ${PKG_SERIAL:+PKG_SERIAL=1} ${COLD:+COLD_BUILD=1} </dev/null 2>&1 | while IFS= read -r line || [ -n "$line" ]; do printf '%(%H:%M:%S)T %s\n' -1 "$line"; done | tee "$LOG"
RC=${PIPESTATUS[0]}
sync
echo "=== [$(date)] make finished rc=$RC ==="
ls -la image/ 2>/dev/null | grep -i '\.trx'
exit $RC
