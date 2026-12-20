#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 swiv
"""make-linux-ffmpeg-build.py: turn the macOS script build-ffmpeg-macos.sh
into build-ffmpeg-linux.sh.

What changes for Linux:
  - no ffplay (and so no SDL2)
  - no RAM disk: a work directory under $TMPDIR or /var/tmp, removed at the end
  - binaries go to ~/.local/bin, man pages to ~/.local/share/man/man1
  - what macOS has in its base system is built here: nasm (x86_64 only),
    zlib, bzip2, OpenSSL (instead of SecureTransport)
  - VideoToolbox, AudioToolbox, CoreText, CoreAudio and Apple's libtool
    are replaced or dropped; libstdc++ is linked statically if the system
    has libstdc++.a; the final check uses readelf instead of otool
  - OpenAL Soft stays on 1.24.3 (1.25 needs GCC 13 or newer)

All other versions are taken from the macOS script as they are: change them
there, then run this again. Nothing is looked up on the network.

Every edit must match the macOS script exactly once. If the macOS script
has changed so that one no longer does, nothing is written and the edit is
named, so you know which part to adjust here.

Usage:
  tools/make-linux-ffmpeg-build.py [build-ffmpeg-macos.sh] [-o build-ffmpeg-linux.sh]
"""

import argparse
import datetime
import os
import re
import sys

# =============================================================================
# The edits. Each: (name, old, new). old is literal unless it starts with
# "re:", then it is a regular expression (MULTILINE) and new may use \1 etc.
# =============================================================================

EDITS = [
    ("header", r"""# build-ffmpeg-macos.sh — build static ffmpeg, ffprobe and ffplay (git
# master) on macOS, with about 30 codec, filter and subtitle libraries.
#
# Self-contained: every source is downloaded fresh from the Internet on
# every run, straight onto an APFS RAM disk, and everything is built there.
# No cache, no Homebrew, no files from anywhere else. The only things written
# outside the RAM disk are the three binaries and their man pages, all
# into /tmp (ffmpeg, ffprobe, ffplay, ffmpeg.1, ffprobe.1, ffplay.1); move
# them wherever you keep your software. The RAM disk is ejected at the end,
# also when the build fails or you press Ctrl-C.
#
# Needs: Apple Silicon and the Xcode command line tools. Every build tool
# (pkgconf, meson, ninja, cmake, autotools) is built from source here.
#
# Settings (environment, all optional):
#   RAMDISK_SIZE=4GiB  RAM disk size
#   OUTDIR=/tmp        where the binaries and man pages are put
#   KEEP_ON_FAILURE=1  leave the RAM disk mounted after a failed build
#   TLS=openssl        build OpenSSL and use it for https:// instead of
#                      Apple's SecureTransport (deprecated, no TLS 1.3)
#   LIBASS_EMOJI=1     patch libass so emoji and symbols in subtitles come
#                      from Noto Emoji (patches/libass/fixlibass.py)
#""", r"""# build-ffmpeg-linux.sh — build static ffmpeg and ffprobe (git master) on
# Linux, with about 30 codec, filter and subtitle libraries.
#
# Generated @DATE@ by tools/make-linux-ffmpeg-build.py from the macOS
# script build-ffmpeg-macos.sh. Change those two, not this file.
#
# Self-contained: every source is downloaded fresh from the Internet on
# every run into a new work directory under $WORKROOT, and everything is
# built there. No cache, no distribution libraries. The only things written
# outside the work directory are ffmpeg and ffprobe (into $OUTDIR) and their
# man pages (into $MANDIR). The work directory is removed at the end, also
# when the build fails or you press Ctrl-C.
#
# Needs: x86_64 or aarch64 Linux with gcc, g++, make, perl (with its core
# modules; Fedora: perl-core), python3, git, curl, tar, xz and binutils.
# Every other build tool (pkgconf, meson, ninja, cmake, autotools, nasm) is
# built from source here, and so are zlib, bzip2 and OpenSSL.
#
# Settings (environment, all optional):
#   WORKROOT=${TMPDIR:-/var/tmp}        where the work directory is made
#                                       (needs about 4 GB on disk, more
#                                       than a tmpfs usually has)
#   OUTDIR=$HOME/.local/bin             where ffmpeg and ffprobe are put
#   MANDIR=$HOME/.local/share/man/man1  where the man pages go (MANDIR= : none)
#   JOBS=N                              parallel jobs (default: 80% of the cores)
#   KEEP_ON_FAILURE=1                   keep the work directory after a failed build
#"""),
    ("header: logs", """# Each step logs to logs/NAME.log on the RAM disk. If a step fails, the end
# of its log is shown before the RAM disk is ejected.""",
     """# Each step logs to logs/NAME.log in the work directory. If a step fails,
# the end of its log is shown before the work directory is removed."""),

    ("settings", """RAMDISK_SIZE="${RAMDISK_SIZE:-4GiB}"
OUTDIR="${OUTDIR:-/tmp}"
""", """WORKROOT="${WORKROOT:-${TMPDIR:-/var/tmp}}"
OUTDIR="${OUTDIR:-$HOME/.local/bin}"
MANDIR="${MANDIR-$HOME/.local/share/man/man1}"
"""),

    # version block (by variable name, so the values may differ)
    # Linux always uses OpenSSL and has no CoreText for the libass patch
    ("no TLS and LIBASS_EMOJI switches", """TLS="${TLS:-securetransport}"
[[ $TLS == securetransport || $TLS == openssl ]] ||
  { echo "TLS must be securetransport or openssl"; exit 1; }
LIBASS_EMOJI="${LIBASS_EMOJI:-0}"
SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
[[ $LIBASS_EMOJI != 1 || -f $SCRIPTDIR/patches/libass/fixlibass.py ]] ||
  { echo "LIBASS_EMOJI=1 needs patches/libass/fixlibass.py next to this script"; exit 1; }
""", ""),
    ("openssl comment", r"re:^(OPENSSLVER=\S+)( +)# .*$", r"\1\2# https:// (SecureTransport on the Mac); LTS series"),
    ("meson comment", r"re:^(MESONVER=\S+)( +)# .*$", r"\1\2# 1.12+ needs Python 3.10"),
    ("nasm version", r"re:^CMAKEVER=.*\n", r"\g<0>NASMVER=3.02          # x86_64 assembly; macOS builds are arm64 only" + "\n"),
    ("m4 comment", r"re:^(M4VER=\S+)( +)# .*$", r"\1\2# the system's m4 may be missing or too old"),
    ("base libraries", r"re:^LIBTOOLVER=.*\n",
     r"\g<0># what macOS has in its base system" + "\n"
     r"ZLIBVER=1.4" + "\n"
     r"BZIP2VER=1.0.8" + "\n"),
    ("openal: 1.24 on Linux", r"re:^OPENALVER=.*$",
     "OPENALVER=1.24.3      # 1.25+ needs C++20 <format>: GCC 13 or newer"),
    ("drop SDL2VER", r"re:^SDL2VER=.*\n", ""),

    ("platform check", """[[ $(uname) == Darwin ]] || { echo "this script is for macOS"; exit 1; }
[[ $(uname -m) == arm64 ]] ||
  { echo "this script is for Apple Silicon (on Intel, x264, x265 and others need nasm)"; exit 1; }""",
     """[[ $(uname) == Linux ]] || { echo "this script is for Linux"; exit 1; }
ARCH="$(uname -m)"
[[ $ARCH == x86_64 || $ARCH == aarch64 ]] ||
  { echo "this script is for x86_64 or aarch64 Linux"; exit 1; }
for t in gcc g++ make perl python3 git curl tar xz readelf ar; do
  command -v "$t" >/dev/null || { echo "missing tool: $t"; exit 1; }
done"""),

    ("work directory", r"""# =============================================================================
# RAM disk, and cleanup when the script ends for any reason
# =============================================================================

VOLNAME="build-ffmpeg-$$"
SANDBOX="/Volumes/$VOLNAME"
DISK_ID=""
STEPLOG=""

finish() {
  local rc=$?
  cd /
  if (( rc != 0 )) && [[ -n $STEPLOG && -f $STEPLOG ]]; then
    echo "!!! build failed, last lines of $STEPLOG:" >&2
    tail -n 40 "$STEPLOG" >&2
  fi
  if [[ -n $DISK_ID ]]; then
    echo "==> total time: $((SECONDS / 60))m $((SECONDS % 60))s"
    df -h "$SANDBOX" 2>/dev/null | awk 'NR==2 {print "==> RAM disk used: " $3 " of " $2}' || true
    if (( rc != 0 )) && [[ $KEEP_ON_FAILURE == 1 ]]; then
      echo "RAM disk left at $SANDBOX. When done:  diskutil eject $DISK_ID" >&2
    else
      diskutil unmountDisk force "$DISK_ID" >/dev/null 2>&1 || true
      diskutil eject "$DISK_ID" >/dev/null 2>&1 ||
        echo "warning: could not eject $DISK_ID, eject it manually" >&2
    fi
  fi
  exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT TERM

DISK_ID="$(diskutil image attach -nomount "ram://$RAMDISK_SIZE" | awk 'NR==1{print $1}')"
[[ $DISK_ID == /dev/disk* ]] || { DISK_ID=""; echo "failed to allocate RAM disk"; exit 1; }
diskutil eraseVolume APFS "$VOLNAME" "$DISK_ID" >/dev/null
cd "$SANDBOX"
mkdir -p dl src logs""", r"""# =============================================================================
# Work directory, and cleanup when the script ends for any reason
# =============================================================================

SANDBOX=""
STEPLOG=""

finish() {
  local rc=$?
  cd /
  if (( rc != 0 )) && [[ -n $STEPLOG && -f $STEPLOG ]]; then
    echo "!!! build failed, last lines of $STEPLOG:" >&2
    tail -n 40 "$STEPLOG" >&2
  fi
  if [[ -n $SANDBOX && -d $SANDBOX ]]; then
    echo "==> total time: $((SECONDS / 60))m $((SECONDS % 60))s"
    du -sh "$SANDBOX" 2>/dev/null | awk '{print "==> work directory used: " $1}' || true
    if (( rc != 0 )) && [[ $KEEP_ON_FAILURE == 1 ]]; then
      echo "work directory left at $SANDBOX. When done:  rm -rf $SANDBOX" >&2
    else
      rm -rf "$SANDBOX" ||
        echo "warning: could not remove $SANDBOX, remove it manually" >&2
    fi
  fi
  exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT TERM

mkdir -p "$WORKROOT"
[[ -w $WORKROOT ]] || { echo "$WORKROOT is not writable"; exit 1; }
avail_kb="$(df -Pk "$WORKROOT" | awk 'NR==2 {print $4}')"
(( avail_kb >= 5 * 1024 * 1024 )) ||
  echo "warning: only $((avail_kb / 1024)) MiB free in $WORKROOT, the build needs about 5 GiB" >&2
SANDBOX="$(mktemp -d "$WORKROOT/build-ffmpeg.XXXXXX")"
cd "$SANDBOX"
mkdir -p dl src logs"""),

    ("build environment", """JOBS="$(sysctl -n hw.ncpu)"
export PATH="$TARGET/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export CC=clang CXX=clang++
export CFLAGS="-O2" CXXFLAGS="-O2\"""",
     """ln -s lib "$TARGET/lib64"           # for builds that pick lib64 by themselves
NCPU="$(nproc)"
JOBS="${JOBS:-$(( NCPU * 4 / 5 > 0 ? NCPU * 4 / 5 : 1 ))}"   # leave 20% for other work
ORIG_PATH="$PATH"
export PATH="$TARGET/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export CC=gcc CXX=g++
export CFLAGS="-O2 -fPIC" CXXFLAGS="-O2 -fPIC"   # gcc links PIE by default"""),

    ("get: wording", "# get FILE URL [DIR] — download FILE onto the RAM disk, unpack it there and",
     "# get FILE URL [DIR] — download FILE into the work directory, unpack it there and"),
    ("get: tar -v", """tar xf "$SANDBOX/dl/$file" -C "$SANDBOX/src\"""",
     """tar xvf "$SANDBOX/dl/$file" -C "$SANDBOX/src\""""),
    ("cmake_static: PIC", """    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 "$@"
  cmake --build _build -j "$JOBS\"""",
     """    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_POSITION_INDEPENDENT_CODE=ON "$@"
  cmake --build _build -j "$JOBS\""""),

    ("meson: runs?", """  chmod 755 "$TARGET/bin/meson"
""", """  chmod 755 "$TARGET/bin/meson"
  "$TARGET/bin/meson" --version ||
    { echo "meson $MESONVER does not run with $(python3 --version)"; exit 1; }
"""),

    ("pkgconf: no fake .pc files", """  # macOS has zlib and bzip2 but no .pc files for them; other .pc files
  # list zlib, and pkg-config --static rejects them without one
  printf '%s\\n' "Name: zlib" "Description: zlib (macOS)" "Version: 1.2.12" \\
    "Libs: -lz" "Cflags:" >"$TARGET/lib/pkgconfig/zlib.pc"
  printf '%s\\n' "Name: bzip2" "Description: bzip2 (macOS)" "Version: 1.0.8" \\
    "Libs: -lbz2" "Cflags:" >"$TARGET/lib/pkgconfig/bzip2.pc"
""", ""),

    ("nasm step", """# m4, autoconf, automake, libtool: only zimg needs them. GNU libtool is
# installed as glibtool/glibtoolize so it never hides Apple's /usr/bin/libtool.
""", """# nasm: the x86_64 assembly of x264, x265, libvpx, aom, SVT-AV1, dav1d, xvid
# and vmaf. aarch64 needs none.
if [[ $ARCH == x86_64 ]]; then
  step nasm
  (
    get "nasm-$NASMVER.tar.xz" "https://www.nasm.us/pub/nasm/releasebuilds/$NASMVER/nasm-$NASMVER.tar.xz"
    ./configure --prefix="$TARGET"
    make -j"$JOBS" nasm ndisasm
    install -m 755 nasm ndisasm "$TARGET/bin/"
  ) >"$STEPLOG" 2>&1
fi

# m4, autoconf, automake, libtool: only zimg needs them.
"""),
    ("libtool: no g prefix", """  ./configure --prefix="$TARGET" --program-prefix=g
""", """  ./configure --prefix="$TARGET"
"""),
    ("zlib, bzip2 steps", """export LIBTOOLIZE=glibtoolize LIBTOOL=glibtool
""", r"""
# =============================================================================
# zlib and bzip2 (part of macOS)
# =============================================================================

step zlib
(
  get "zlib-$ZLIBVER.tar.gz" "$GH/madler/zlib/releases/download/v$ZLIBVER/zlib-$ZLIBVER.tar.gz"
  ./configure --prefix="$TARGET" --static
  make -j"$JOBS"
  make install
) >"$STEPLOG" 2>&1

# plain Makefile without .pc file: build only the library, install by hand
step bzip2
(
  get "bzip2-$BZIP2VER.tar.gz" "https://sourceware.org/pub/bzip2/bzip2-$BZIP2VER.tar.gz"
  make -j"$JOBS" libbz2.a CC="$CC" CFLAGS="$CFLAGS -D_FILE_OFFSET_BITS=64"
  install -m 644 libbz2.a "$TARGET/lib/"
  install -m 644 bzlib.h "$TARGET/include/"
  printf '%s\n' "prefix=$TARGET" 'libdir=${prefix}/lib' 'includedir=${prefix}/include' \
    "Name: bzip2" "Description: bzip2 compression library" "Version: $BZIP2VER" \
    'Libs: -L${libdir} -lbz2' 'Cflags: -I${includedir}' >"$TARGET/lib/pkgconfig/bzip2.pc"
) >"$STEPLOG" 2>&1
"""),

    ("vorbis: clang fix not needed", """  perl -pi -e 's/-force_cpusubtype_ALL//g' configure    # clang rejects it
""", ""),

    ("gsm: -fPIC", """  install -d "$TARGET/man/man1" "$TARGET/man/man3" "$TARGET/include/gsm" "$TARGET/lib"
  make -j"$JOBS"
  make install
""", """  install -d "$TARGET/man/man1" "$TARGET/man/man3" "$TARGET/include/gsm" "$TARGET/lib"
  # the Makefile sets its own flags; add -fPIC, gcc links PIE by default
  gsmflags="-c -O2 -fPIC -DNeedFunctionPrototypes=1 -Wall -Wno-comment"
  make -j"$JOBS" CCFLAGS="$gsmflags"
  make install CCFLAGS="$gsmflags"
"""),

    ("openal comment", """# OpenAL Soft is C++; ffmpeg needs -lstdc++ and the CoreAudio frameworks
# to link it statically (EXTRA_LIBS below)""",
     """# OpenAL Soft is C++; ffmpeg needs -lstdc++ and -ldl to link it statically
# (EXTRA_LIBS below). It loads its PipeWire, PulseAudio and ALSA backends
# at run time, for those whose headers it found here."""),

    ("x265: comment", "# without the C API, link both into the 8-bit build (which exports the API and\n"
                      "# picks the bit depth at runtime), then merge the three archives with libtool.",
     "# without the C API, link both into the 8-bit build (which exports the API and\n"
     "# picks the bit depth at runtime), then merge the three archives with ar."),
    ("x265: PIC, no libnuma", """      -DCMAKE_POLICY_VERSION_MINIMUM=3.5 "$@"
    cmake --build "$dir" -j "$JOBS\"""",
     """      -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_POSITION_INDEPENDENT_CODE=ON \\
      -DENABLE_LIBNUMA=OFF "$@"
    cmake --build "$dir" -j "$JOBS\""""),
    ("x265: ar instead of libtool", """  # one archive with all three; cmake --install then installs this one
  mv _build8/libx265.a _build8/libx265_main.a
  libtool -static -o _build8/libx265.a \\
    _build8/libx265_main.a _build8/libx265_main10.a _build8/libx265_main12.a
""", """  # one archive with all three (an ar MRI script, as x265's own multilib.sh
  # does); cmake --install then installs this one
  mv _build8/libx265.a _build8/libx265_main.a
  ar -M <<'MRI'
CREATE _build8/libx265.a
ADDLIB _build8/libx265_main.a
ADDLIB _build8/libx265_main10.a
ADDLIB _build8/libx265_main12.a
SAVE
END
MRI
"""),
    ("x265.pc: libstdc++", """  # writes no x265.pc. Write one; x265 is C++, hence -lc++.""",
     """  # writes no x265.pc. Write one; x265 is C++, hence -lstdc++."""),
    ("x265.pc: libs", "Libs.private: -lc++ -lpthread", "Libs.private: -lstdc++ -lm -lpthread"),

    ("vpx: PIC", "    --enable-vp8 --enable-vp9 \\\n", "    --enable-vp8 --enable-vp9 --enable-pic \\\n"),
    ("vidstab: SSE on x86_64", """  echo "# no SSE on arm64" >CMakeModules/FindSSE.cmake
""", """  [[ $ARCH == x86_64 ]] || echo "# no SSE on $ARCH" >CMakeModules/FindSSE.cmake
"""),
    ("harfbuzz: no CoreText", "-Dfreetype=enabled -Dcoretext=enabled", "-Dfreetype=enabled -Dcoretext=disabled"),
    ("libass: no CoreText", """# LIBASS_EMOJI=1: route emoji and symbols in libass's CoreText font fallback
# to Noto Emoji (written for libass 0.17.5; needs the font installed)
step libass
(""", """# no fontconfig and no CoreText here: libass has no system font provider,
# so give the subtitles filter fontsdir= (and drawtext fontfile=)
step libass
("""),
    ("libass: no emoji patch", """  [[ $LIBASS_EMOJI != 1 ]] || python3 "$SCRIPTDIR/patches/libass/fixlibass.py"
""", ""),
    ("libass: options", "meson_static -Dfontconfig=disabled -Dcoretext=enabled",
     "meson_static -Dfontconfig=disabled -Dcoretext=disabled -Drequire-system-font-provider=false"),
    ("zmq: comment", "# old clang complaint;", "# old compiler complaint;"),
    ("zmq: no system extras", "autotools --without-docs --disable-Werror",
     "autotools --without-docs --disable-Werror --disable-libbsd --disable-libunwind"),

    ("SDL2 and conditional OpenSSL -> OpenSSL", """# SDL2: the window and sound output of ffplay
step sdl2
(
  get "SDL2-$SDL2VER.tar.gz" \\
      "$GH/libsdl-org/SDL/releases/download/release-$SDL2VER/SDL2-$SDL2VER.tar.gz"
  ./configure --prefix="$TARGET" --disable-shared --enable-static \\
    --disable-video-x11 --enable-arm-simd --enable-arm-neon
  perl -pi -e 's/-Werror=declaration-after-statement//g' Makefile
  make -j"$JOBS"
  make install
) >"$STEPLOG" 2>&1

# OpenSSL instead of Apple's SecureTransport, only with TLS=openssl. It
# reads the certificate bundle macOS keeps in /etc/ssl/cert.pem.
if [[ $TLS == openssl ]]; then
  step openssl
  (
    get "openssl-$OPENSSLVER.tar.gz" \\
        "$GH/openssl/openssl/releases/download/openssl-$OPENSSLVER/openssl-$OPENSSLVER.tar.gz"
    ./Configure --prefix="$TARGET" --libdir=lib --openssldir=/etc/ssl no-shared no-tests
    make -j"$JOBS"
    make install_sw
  ) >"$STEPLOG" 2>&1
fi
""", """# OpenSSL for https:// (the Mac build uses SecureTransport). Its settings
# directory is the system's, so it finds the distribution's CA certificates.
step openssl
(
  get "openssl-$OPENSSLVER.tar.gz" \\
      "$GH/openssl/openssl/releases/download/openssl-$OPENSSLVER/openssl-$OPENSSLVER.tar.gz"
  ssldir=/etc/ssl
  [[ -d /etc/pki/tls ]] && ssldir=/etc/pki/tls      # Fedora, RHEL
  ./Configure --prefix="$TARGET" --libdir=lib --openssldir="$ssldir" no-shared no-tests
  make -j"$JOBS"
  make install_sw
) >"$STEPLOG" 2>&1
"""),

    ("ffmpeg section title", "# ffmpeg, ffprobe, ffplay\n", "# ffmpeg, ffprobe\n"),
    ("extra libs", """# -lstdc++ for the C++ libraries (x265, snappy, zmq, openal); OpenAL Soft
# also needs the CoreAudio frameworks when it is linked statically
EXTRA_LIBS="-lstdc++ -logg -lvorbis -framework CoreAudio -framework AudioToolbox -framework CoreFoundation\"""",
     """# -lstdc++ for the C++ libraries (x265, snappy, zmq, openal); -ldl and
# -lpthread for OpenAL Soft and OpenSSL
EXTRA_LIBS="-lstdc++ -logg -lvorbis -lm -ldl -lpthread"

# Link libstdc++ statically: the linker finds libstdc++.a in $TARGET/lib
# before the system's libstdc++.so. Some distributions put libstdc++.a in a
# package of its own (Fedora, RHEL: libstdc++-static).
STATIC_CXX=0
cxxa="$(g++ -print-file-name=libstdc++.a)"
if [[ $cxxa == /* && -f $cxxa ]]; then
  ln -sf "$cxxa" "$TARGET/lib/libstdc++.a"
  STATIC_CXX=1
else
  echo "warning: no libstdc++.a, so ffmpeg will need the system's libstdc++.so.6" >&2
fi"""),
    ("ffmpeg: no tls_flags", """
# the two cannot be combined
if [[ $TLS == openssl ]]; then
  tls_flags=(--enable-openssl --disable-securetransport)
else
  tls_flags=(--enable-securetransport --disable-openssl)
fi
""", ""),
    ("ffmpeg: static libgcc", """    --extra-ldflags="-L$TARGET/lib" \\""",
     """    --extra-ldflags="-L$TARGET/lib -static-libgcc" \\"""),
    ("ffmpeg: Linux options", """    --enable-videotoolbox --enable-audiotoolbox \\
    "${tls_flags[@]}" \\
    --enable-pthreads --enable-gray \\
    --enable-ffplay --enable-sdl2 \\
""", """    --disable-autodetect --enable-iconv \\
    --enable-openssl \\
    --enable-pthreads --enable-gray \\
    --disable-ffplay \\
"""),

    ("check and install", r"""FFSRC="$SANDBOX/src/ffmpeg"
STEPLOG=""
for bin in ffmpeg ffprobe ffplay; do
  [[ -x $FFSRC/$bin ]] || { echo "!!! $bin was not built"; exit 1; }
  # refuse a binary that links anything outside the base system
  if otool -L "$FFSRC/$bin" | tail -n +2 | grep -v -e '^[[:space:]]*/usr/lib/' -e '^[[:space:]]*/System/'; then
    echo "!!! $bin links the non-system libraries listed above"; exit 1
  fi
done

echo "==> copying to $OUTDIR"
for bin in ffmpeg ffprobe ffplay; do
  # never write into an existing directory of that name
  [[ ! -d $OUTDIR/$bin ]] || { echo "!!! $OUTDIR/$bin is a directory"; exit 1; }
  install -m 755 "$FFSRC/$bin" "$OUTDIR/"     # already stripped by ffmpeg's make
  pod2man "$FFSRC/doc/$bin.pod" "$OUTDIR/$bin.1"
done
"$OUTDIR/ffmpeg" -hide_banner -version | head -n 1
cat <<EOF

Done: ffmpeg, ffprobe, ffplay and their man pages (.1) are in $OUTDIR.
Move them wherever you keep your software, for example:
  sudo install -m 755 $OUTDIR/ffmpeg $OUTDIR/ffprobe $OUTDIR/ffplay /usr/local/bin/
  sudo install -d /usr/local/share/man/man1
  sudo install -m 644 $OUTDIR/ffmpeg.1 $OUTDIR/ffprobe.1 $OUTDIR/ffplay.1 /usr/local/share/man/man1/
EOF
# finish() ejects the RAM disk""", r"""FFSRC="$SANDBOX/src/ffmpeg"
STEPLOG=""
# what a binary may need from the system: glibc, and libstdc++ and libgcc_s
# when libstdc++ could not be linked statically
allowed='^(ld-linux[-a-z0-9_]*\.so|libc\.so|libm\.so|libmvec\.so|libpthread\.so|libdl\.so|librt\.so'
(( STATIC_CXX )) || allowed+='|libstdc\+\+\.so|libgcc_s\.so'
allowed+=')'
for bin in ffmpeg ffprobe; do
  [[ -x $FFSRC/$bin ]] || { echo "!!! $bin was not built"; exit 1; }
  # refuse a binary that needs anything outside the base system
  if readelf -d "$FFSRC/$bin" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | grep -Ev "$allowed"; then
    echo "!!! $bin needs the non-system libraries listed above"; exit 1
  fi
done

echo "==> copying to $OUTDIR"
mkdir -p "$OUTDIR"
[[ -z $MANDIR ]] || mkdir -p "$MANDIR"
for bin in ffmpeg ffprobe; do
  # never write into an existing directory of that name
  [[ ! -d $OUTDIR/$bin ]] || { echo "!!! $OUTDIR/$bin is a directory"; exit 1; }
  install -m 755 "$FFSRC/$bin" "$OUTDIR/"     # already stripped by ffmpeg's make
  if [[ -n $MANDIR ]]; then
    pod2man "$FFSRC/doc/$bin.pod" "$MANDIR/$bin.1" ||
      echo "warning: no man page for $bin (pod2man missing?)" >&2
  fi
done
"$OUTDIR/ffmpeg" -hide_banner -version | sed -n 1p
echo
echo "Done: ffmpeg and ffprobe are in $OUTDIR${MANDIR:+, their man pages in $MANDIR}."
case ":$ORIG_PATH:" in
  *":$OUTDIR:"*) ;;
  *) echo "Note: $OUTDIR is not on your PATH." ;;
esac
# finish() removes the work directory"""),
]

# Words that must not be left in the result (outside the generator's own
# header line). A hit means the macOS script gained something new to port.
LEFTOVERS = ["RAM disk", "diskutil", "otool", "-framework", "SDL2", "sysctl", "TLS=",
             "tls_flags", "LIBASS_EMOJI", "fixlibass", "SCRIPTDIR",
             "clang", "glibtool", "coretext=enabled", "securetransport",
             "videotoolbox", "audiotoolbox", "/tmp"]

def port(text):
    errors = []
    for name, old, new in EDITS:
        if old.startswith("re:"):
            rx = re.compile(old[3:], re.M)
            n = len(rx.findall(text))
            if n == 1:
                text = rx.sub(new, text)
        else:
            n = text.count(old)
            if n == 1:
                text = text.replace(old, new)
        if n != 1:
            errors.append("edit '%s': found %d times, expected once" % (name, n))
    for word in LEFTOVERS:
        rx = re.compile(r"(?<![\w-])" + re.escape(word) + r"(?!\w)")
        if rx.search(text):
            line = next(l for l in text.splitlines() if rx.search(l))
            errors.append("left over '%s' in: %s" % (word, line.strip()))
    return text, errors


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser(description="Make build-ffmpeg-linux.sh from the macOS script.")
    ap.add_argument("source", nargs="?", default=os.path.join(here, os.pardir, "build-ffmpeg-macos.sh"))
    ap.add_argument("-o", "--output", default=None, help="default: build-ffmpeg-linux.sh next to the source")
    a = ap.parse_args()
    out = a.output or os.path.join(os.path.dirname(os.path.abspath(a.source)), "build-ffmpeg-linux.sh")

    with open(a.source, encoding="utf-8") as f:
        src = f.read()
    text, errors = port(src)
    if errors:
        print("Not written; the macOS script no longer matches these edits:", file=sys.stderr)
        for e in errors:
            print("  " + e, file=sys.stderr)
        return 1

    text = text.replace("@DATE@", datetime.date.today().isoformat())
    with open(out, "w", encoding="utf-8") as f:
        f.write(text)
    os.chmod(out, 0o755)
    print("Wrote " + out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
