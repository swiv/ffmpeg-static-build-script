#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 swiv
#
# build-ffmpeg-linux.sh — build static ffmpeg and ffprobe (git master) on
# Linux, with about 30 codec, filter and subtitle libraries.
#
# Generated 2026-12-20 by tools/make-linux-ffmpeg-build.py from the macOS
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
#
# ffmpeg, x264, x265, libvpx, aom, SVT-AV1 and dav1d are shallow git clones
# of master on every run; everything else is a release tarball.
#
# Each step logs to logs/NAME.log in the work directory. If a step fails,
# the end of its log is shown before the work directory is removed.

set -euo pipefail

WORKROOT="${WORKROOT:-${TMPDIR:-/var/tmp}}"
OUTDIR="${OUTDIR:-$HOME/.local/bin}"
MANDIR="${MANDIR-$HOME/.local/share/man/man1}"
KEEP_ON_FAILURE="${KEEP_ON_FAILURE:-0}"

# build tools
PKGCONFVER=3.0.11     # builds with meson since 3.x
MESONVER=1.11.2       # 1.12+ needs Python 3.10
NINJAVER=1.13.2
CMAKEVER=4.5.2
NASMVER=3.02          # x86_64 assembly; macOS builds are arm64 only
M4VER=1.4.21          # the system's m4 may be missing or too old
AUTOCONFVER=2.73      # autotools only for zimg, which ships no configure
AUTOMAKEVER=1.20
LIBTOOLVER=2.6.2
# what macOS has in its base system
ZLIBVER=1.4
BZIP2VER=1.0.8
# audio
OGGVER=1.3.6
VORBISVER=1.3.7
OPUSVER=1.6.1
SPEEXVER=1.2.1
LAMEVER=4.1
TWOLAMEVER=0.4.0
FDKAACVER=3.0.0
GSMVER=1.0.24
OPENCOREAMRVER=0.1.6
VOAMRWBENCVER=0.1.3
SOXRVER=0.1.3
OPENALVER=1.24.3      # 1.25+ needs C++20 <format>: GCC 13 or newer
# video
XVIDVER=1.3.7
THEORAVER=1.2.0
VIDSTABVER=1.1.2
WEBPVER=1.6.0
ZIMGVER=3.0.6
VMAFVER=3.2.1
# text and subtitles
LIBPNGVER=1.6.59
FREETYPEVER=2.15.0
FRIBIDIVER=1.0.18
HARFBUZZVER=15.2.0
LIBASSVER=0.17.5
# other
SNAPPYVER=1.3.1
ZMQVER=4.3.5
OPENSSLVER=3.5.10     # https:// (SecureTransport on the Mac); LTS series

[[ $(uname) == Linux ]] || { echo "this script is for Linux"; exit 1; }
ARCH="$(uname -m)"
[[ $ARCH == x86_64 || $ARCH == aarch64 ]] ||
  { echo "this script is for x86_64 or aarch64 Linux"; exit 1; }
for t in gcc g++ make perl python3 git curl tar xz readelf ar; do
  command -v "$t" >/dev/null || { echo "missing tool: $t"; exit 1; }
done

# =============================================================================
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
mkdir -p dl src logs

# =============================================================================
# Build environment: base system + what this script builds, nothing else
# =============================================================================

TARGET="$SANDBOX/support"
mkdir -p "$TARGET/bin" "$TARGET/lib/pkgconfig" "$TARGET/include"
ln -s lib "$TARGET/lib64"           # for builds that pick lib64 by themselves
NCPU="$(nproc)"
JOBS="${JOBS:-$(( NCPU * 4 / 5 > 0 ? NCPU * 4 / 5 : 1 ))}"   # leave 20% for other work
ORIG_PATH="$PATH"
export PATH="$TARGET/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export CC=gcc CXX=g++
export CFLAGS="-O2 -fPIC" CXXFLAGS="-O2 -fPIC"   # gcc links PIE by default
export CPPFLAGS="-I$TARGET/include"
export LDFLAGS="-L$TARGET/lib"
export PKG_CONFIG_LIBDIR="$TARGET/lib/pkgconfig"
export CMAKE_PREFIX_PATH="$TARGET"
unset PKG_CONFIG_PATH CPATH LIBRARY_PATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH

# step NAME — announce a step and send its output to logs/NAME.log
step() {
  echo "==> $1"
  STEPLOG="$SANDBOX/logs/$1.log"
}

# get FILE URL [DIR] — download FILE into the work directory, unpack it there and
# cd into it. DIR defaults to the file name without .tar.*
get() {
  local file=$1 url=$2 dir=${3:-${1%.tar.*}}
  curl -fsSL --retry 3 --retry-delay 5 --connect-timeout 30 \
    --speed-limit 1024 --speed-time 60 -o "$SANDBOX/dl/$file" "$url"
  tar xvf "$SANDBOX/dl/$file" -C "$SANDBOX/src"
  cd "$SANDBOX/src/$dir"
}

# clone DIR URL — shallow clone of the current master, then cd into it
clone() {
  git clone --depth 1 --recurse-submodules --shallow-submodules "$2" "$SANDBOX/src/$1"
  cd "$SANDBOX/src/$1"
}

# Three ways a library gets built, static, into $TARGET:
autotools() {                 # ./configure && make && make install
  ./configure --prefix="$TARGET" --enable-static --disable-shared "$@"
  make -j"$JOBS"
  make install
}
cmake_static() {              # CMAKE_POLICY_VERSION_MINIMUM: old projects
  cmake -S . -B _build -DCMAKE_INSTALL_PREFIX="$TARGET" -DCMAKE_INSTALL_LIBDIR=lib \
    -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_POSITION_INDEPENDENT_CODE=ON "$@"
  cmake --build _build -j "$JOBS"
  cmake --install _build
}
meson_static() {
  meson setup _build --prefix="$TARGET" --libdir=lib --buildtype=release \
    --default-library=static --prefer-static "$@"
  meson install -C _build
}

# Each step below runs in ( ... ) with its output going to its log. With
# set -e, any failing command stops the step and the whole script, and
# finish() shows the end of that log.

SF=https://downloads.sourceforge.net/project
XIPH=https://downloads.xiph.org/releases
GH=https://github.com

# =============================================================================
# Build tools
# =============================================================================

step meson                                    # runs from its source tree
(
  get "meson-$MESONVER.tar.gz" \
      "$GH/mesonbuild/meson/releases/download/$MESONVER/meson-$MESONVER.tar.gz"
  printf '#!/bin/sh\nexec python3 "%s/meson.py" "$@"\n' "$PWD" >"$TARGET/bin/meson"
  chmod 755 "$TARGET/bin/meson"
  "$TARGET/bin/meson" --version ||
    { echo "meson $MESONVER does not run with $(python3 --version)"; exit 1; }
) >"$STEPLOG" 2>&1

step ninja
(
  get "ninja-$NINJAVER.tar.gz" "$GH/ninja-build/ninja/archive/refs/tags/v$NINJAVER.tar.gz"
  python3 configure.py --bootstrap
  install -m 755 ninja "$TARGET/bin/"
) >"$STEPLOG" 2>&1

# pkgconf 3.x builds with meson. Its option names have changed between
# releases, so use the ones this release's options file has. The system
# dirs are required: without them pkgconf would treat $TARGET/lib as the
# system libdir.
step pkgconf
(
  get "pkgconf-$PKGCONFVER.tar.gz" \
      "https://distfiles.ariadne.space/pkgconf/pkgconf-$PKGCONFVER.tar.gz"
  f=meson_options.txt; [[ -f $f ]] || f=meson.options
  opt_type() {                  # type of option $1, empty if there is none
    perl -0777 -ne "print \$1 if /option\(\s*'$1'\s*,\s*type\s*:\s*'(\w+)'/s" "$f"
  }
  pick() {                      # the first of these names that exists
    local n
    for n in "$@"; do
      if [[ -n $(opt_type "$n") ]]; then echo "$n"; return 0; fi
    done
  }
  libdir=$(pick with-system-libdir SYSTEM_LIBDIR)
  incdir=$(pick with-system-includedir SYSTEM_INCLUDEDIR)
  pcdir=$(pick with-pkg-config-dir PKGCONFIGDIR)
  [[ -n $libdir && -n $incdir ]] || { echo "no system-libdir/includedir option in $f"; exit 1; }
  opts=("-D$libdir=/usr/lib" "-D$incdir=/usr/include")
  [[ -z $pcdir ]] || opts+=("-D$pcdir=$TARGET/lib/pkgconfig")
  case "$(opt_type tests)" in
    feature) opts+=(-Dtests=disabled) ;;
    boolean) opts+=(-Dtests=false) ;;
  esac
  echo "meson options: ${opts[*]}"
  meson_static "${opts[@]}"
  ln -sf pkgconf "$TARGET/bin/pkg-config"     # ffmpeg looks for this name
) >"$STEPLOG" 2>&1
export PKG_CONFIG="$TARGET/bin/pkgconf"

step cmake
(
  get "cmake-$CMAKEVER.tar.gz" "https://cmake.org/files/v${CMAKEVER%.*}/cmake-$CMAKEVER.tar.gz"
  ./bootstrap --prefix="$TARGET" --parallel="$JOBS" --no-qt-gui -- \
    -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF -DCMAKE_USE_OPENSSL=OFF
  make -j"$JOBS"
  make install
) >"$STEPLOG" 2>&1

# nasm: the x86_64 assembly of x264, x265, libvpx, aom, SVT-AV1, dav1d, xvid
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
step autotools
(
  get "m4-$M4VER.tar.xz" "https://ftp.gnu.org/gnu/m4/m4-$M4VER.tar.xz"
  ./configure --prefix="$TARGET"
  make -j"$JOBS"
  make install
  get "autoconf-$AUTOCONFVER.tar.xz" "https://ftp.gnu.org/gnu/autoconf/autoconf-$AUTOCONFVER.tar.xz"
  ./configure --prefix="$TARGET"
  make -j"$JOBS"
  make install
  get "automake-$AUTOMAKEVER.tar.xz" "https://ftp.gnu.org/gnu/automake/automake-$AUTOMAKEVER.tar.xz"
  ./configure --prefix="$TARGET"
  make -j"$JOBS"
  make install
  get "libtool-$LIBTOOLVER.tar.xz" "https://ftp.gnu.org/gnu/libtool/libtool-$LIBTOOLVER.tar.xz"
  ./configure --prefix="$TARGET"
  make -j"$JOBS"
  make install
) >"$STEPLOG" 2>&1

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

# =============================================================================
# Audio
# =============================================================================

step ogg
(
  get "libogg-$OGGVER.tar.gz" "$XIPH/ogg/libogg-$OGGVER.tar.gz"
  autotools
) >"$STEPLOG" 2>&1

step vorbis
(
  get "libvorbis-$VORBISVER.tar.gz" "$XIPH/vorbis/libvorbis-$VORBISVER.tar.gz"
  autotools --with-ogg="$TARGET" --disable-docs --disable-examples
) >"$STEPLOG" 2>&1

step opus
(
  get "opus-$OPUSVER.tar.gz" "$XIPH/opus/opus-$OPUSVER.tar.gz"
  autotools --disable-doc --disable-extra-programs
) >"$STEPLOG" 2>&1

step speex
(
  get "speex-$SPEEXVER.tar.gz" "$XIPH/speex/speex-$SPEEXVER.tar.gz"
  autotools --disable-binaries
) >"$STEPLOG" 2>&1

# encoder only: ffmpeg decodes MP3 itself, and LAME 4's decoder would
# need libmpg123
step lame
(
  get "lame-$LAMEVER.tar.gz" "$SF/lame/lame/$LAMEVER/lame-$LAMEVER.tar.gz"
  autotools --disable-frontend --disable-decoder
) >"$STEPLOG" 2>&1

step twolame
(
  get "twolame-$TWOLAMEVER.tar.gz" "$SF/twolame/twolame/$TWOLAMEVER/twolame-$TWOLAMEVER.tar.gz"
  autotools
) >"$STEPLOG" 2>&1

step fdk-aac
(
  get "fdk-aac-$FDKAACVER.tar.gz" "$SF/opencore-amr/fdk-aac/fdk-aac-$FDKAACVER.tar.gz"
  autotools
) >"$STEPLOG" 2>&1

# plain Makefile: point its install paths at $TARGET
step gsm
(
  get "gsm-$GSMVER.tar.gz" "https://www.quut.com/gsm/gsm-$GSMVER.tar.gz" \
      "gsm-${GSMVER%.*}-pl${GSMVER##*.}"
  perl -pi -e "s#^INSTALL_ROOT.*#INSTALL_ROOT = $TARGET#;
               s#_ROOT\)/inc#_ROOT)/include#g;
               s#(GSM_INSTALL_INC.*)include#\${1}include/gsm#" Makefile
  install -d "$TARGET/man/man1" "$TARGET/man/man3" "$TARGET/include/gsm" "$TARGET/lib"
  # the Makefile sets its own flags; add -fPIC, gcc links PIE by default
  gsmflags="-c -O2 -fPIC -DNeedFunctionPrototypes=1 -Wall -Wno-comment"
  make -j"$JOBS" CCFLAGS="$gsmflags"
  make install CCFLAGS="$gsmflags"
) >"$STEPLOG" 2>&1

step opencore-amr
(
  get "opencore-amr-$OPENCOREAMRVER.tar.gz" \
      "$SF/opencore-amr/opencore-amr/opencore-amr-$OPENCOREAMRVER.tar.gz"
  autotools
) >"$STEPLOG" 2>&1

step vo-amrwbenc
(
  get "vo-amrwbenc-$VOAMRWBENCVER.tar.gz" \
      "$SF/opencore-amr/vo-amrwbenc/vo-amrwbenc-$VOAMRWBENCVER.tar.gz"
  autotools
) >"$STEPLOG" 2>&1

step soxr
(
  get "soxr-$SOXRVER-Source.tar.xz" "$SF/soxr/soxr-$SOXRVER-Source.tar.xz"
  cmake_static -DBUILD_TESTS=OFF -DBUILD_EXAMPLES=OFF -DWITH_OPENMP=OFF \
    -DWITH_LSR_BINDINGS=OFF
) >"$STEPLOG" 2>&1

# OpenAL Soft is C++; ffmpeg needs -lstdc++ and -ldl to link it statically
# (EXTRA_LIBS below). It loads its PipeWire, PulseAudio and ALSA backends
# at run time, for those whose headers it found here.
step openal
(
  get "openal-soft-$OPENALVER.tar.gz" "$GH/kcat/openal-soft/archive/refs/tags/$OPENALVER.tar.gz"
  cmake_static -DLIBTYPE=STATIC -DALSOFT_UTILS=OFF -DALSOFT_EXAMPLES=OFF \
    -DALSOFT_TESTS=OFF
) >"$STEPLOG" 2>&1

# =============================================================================
# Video
# =============================================================================

step x264
(
  clone x264 "https://code.videolan.org/videolan/x264.git"
  ./configure --prefix="$TARGET" --enable-static --enable-pic --disable-cli
  make -j"$JOBS"
  make install
) >"$STEPLOG" 2>&1

# x265 as "multilib": 8, 10 and 12 bit in one libx265.a, so ffmpeg can encode
# HEVC Main, Main10 and Main12. x265's documented way: build 12 and 10 bit
# without the C API, link both into the 8-bit build (which exports the API and
# picks the bit depth at runtime), then merge the three archives with ar.
step x265
(
  clone x265 "$GH/videolan/x265.git"
  # cmake 4 refuses cmake_policy(SET CMPxxxx OLD) for removed policies
  perl -ni -e 'print unless /cmake_policy\s*\(\s*SET\s+CMP\d+\s+OLD\s*\)/' source/CMakeLists.txt
  x265_one() {                  # x265_one BUILDDIR [cmake args...]
    local dir=$1
    shift
    cmake -S source -B "$dir" -DCMAKE_INSTALL_PREFIX="$TARGET" \
      -DCMAKE_BUILD_TYPE=Release -DENABLE_SHARED=OFF -DENABLE_CLI=OFF \
      -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
      -DENABLE_LIBNUMA=OFF "$@"
    cmake --build "$dir" -j "$JOBS"
  }
  x265_one _build12 -DHIGH_BIT_DEPTH=ON -DMAIN12=ON -DEXPORT_C_API=OFF
  x265_one _build10 -DHIGH_BIT_DEPTH=ON -DEXPORT_C_API=OFF
  mkdir -p _build8
  cp _build12/libx265.a _build8/libx265_main12.a
  cp _build10/libx265.a _build8/libx265_main10.a
  # EXTRA_LINK_FLAGS=-L. : the link runs inside _build8
  x265_one _build8 -DEXTRA_LIB="x265_main10.a;x265_main12.a" \
    -DEXTRA_LINK_FLAGS=-L. -DLINKED_10BIT=ON -DLINKED_12BIT=ON
  # one archive with all three (an ar MRI script, as x265's own multilib.sh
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
  cmake --install _build8
  # A shallow clone has no tags, so x265 cannot work out its version and
  # writes no x265.pc. Write one; x265 is C++, hence -lstdc++.
  if [[ ! -f $TARGET/lib/pkgconfig/x265.pc ]]; then
    cat >"$TARGET/lib/pkgconfig/x265.pc" <<EOF
prefix=$TARGET
libdir=\${prefix}/lib
includedir=\${prefix}/include
Name: x265
Description: H.265/HEVC video encoder (8, 10 and 12 bit)
Version: 4.1
Libs: -L\${libdir} -lx265
Libs.private: -lstdc++ -lm -lpthread
Cflags: -I\${includedir}
EOF
  fi
) >"$STEPLOG" 2>&1

step vpx
(
  clone libvpx "https://chromium.googlesource.com/webm/libvpx"
  ./configure --prefix="$TARGET" --disable-shared --enable-static \
    --enable-vp8 --enable-vp9 --enable-pic \
    --disable-unit-tests --disable-examples --disable-docs --disable-tools
  make -j"$JOBS"
  make install
) >"$STEPLOG" 2>&1

step aom
(
  clone aom "https://aomedia.googlesource.com/aom"
  cmake_static -DENABLE_TESTS=OFF -DENABLE_TESTDATA=OFF -DENABLE_DOCS=OFF \
    -DENABLE_EXAMPLES=OFF -DENABLE_TOOLS=OFF
) >"$STEPLOG" 2>&1

step svt-av1
(
  clone svtav1 "https://gitlab.com/AOMediaCodec/SVT-AV1.git"
  cmake_static -DBUILD_APPS=OFF -DBUILD_TESTING=OFF
) >"$STEPLOG" 2>&1

step dav1d
(
  clone dav1d "https://code.videolan.org/videolan/dav1d.git"
  meson_static -Denable_tools=false -Denable_tests=false
) >"$STEPLOG" 2>&1

# unpacks to plain "xvidcore"; install only the static library
step xvid
(
  get "xvidcore-$XVIDVER.tar.gz" "https://downloads.xvid.com/downloads/xvidcore-$XVIDVER.tar.gz" \
      xvidcore
  cd build/generic
  ./configure --prefix="$TARGET"
  make -j"$JOBS"
  install -m 644 =build/libxvidcore.a "$TARGET/lib/"
  install -m 644 ../../src/xvid.h "$TARGET/include/"
) >"$STEPLOG" 2>&1

step theora
(
  get "libtheora-$THEORAVER.tar.gz" "$XIPH/theora/libtheora-$THEORAVER.tar.gz"
  autotools --disable-asm --disable-examples --disable-oggtest --disable-vorbistest \
    --with-ogg="$TARGET" --with-vorbis="$TARGET"
) >"$STEPLOG" 2>&1

step vidstab
(
  get "vid.stab-$VIDSTABVER.tar.gz" "$GH/georgmartius/vid.stab/archive/refs/tags/v$VIDSTABVER.tar.gz"
  [[ $ARCH == x86_64 ]] || echo "# no SSE on $ARCH" >CMakeModules/FindSSE.cmake
  cmake_static -DUSE_OMP=OFF
) >"$STEPLOG" 2>&1

step webp
(
  get "libwebp-$WEBPVER.tar.gz" \
      "https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-$WEBPVER.tar.gz"
  autotools --disable-gl --disable-sdl --disable-png --disable-jpeg --disable-tiff \
    --disable-gif --disable-wic --enable-libwebpmux --enable-libwebpdemux
) >"$STEPLOG" 2>&1

# zimg (zscale filter: scaling, colour spaces, HDR tone mapping); the
# GitHub tarball has no configure script, hence the autotools above
step zimg
(
  get "zimg-$ZIMGVER.tar.gz" "$GH/sekrit-twc/zimg/archive/refs/tags/release-$ZIMGVER.tar.gz" \
      "zimg-release-$ZIMGVER"
  autoreconf -fi
  autotools
) >"$STEPLOG" 2>&1

# VMAF quality metric; the meson project is in libvmaf/
step vmaf
(
  get "vmaf-$VMAFVER.tar.gz" "$GH/Netflix/vmaf/archive/refs/tags/v$VMAFVER.tar.gz"
  cd libvmaf
  meson_static -Denable_tests=false -Denable_docs=false -Dbuilt_in_models=true
) >"$STEPLOG" 2>&1

# =============================================================================
# Text and subtitles (drawtext, subtitles filter)
# =============================================================================

step libpng
(
  get "libpng-$LIBPNGVER.tar.xz" "$SF/libpng/libpng16/$LIBPNGVER/libpng-$LIBPNGVER.tar.xz"
  autotools
) >"$STEPLOG" 2>&1

step freetype
(
  get "freetype-$FREETYPEVER.tar.xz" \
      "https://download.savannah.gnu.org/releases/freetype/freetype-$FREETYPEVER.tar.xz"
  autotools --with-harfbuzz=no --with-brotli=no
) >"$STEPLOG" 2>&1

# meson, library only: the autotools build wants help2man for its man page
step fribidi
(
  get "fribidi-$FRIBIDIVER.tar.xz" \
      "$GH/fribidi/fribidi/releases/download/v$FRIBIDIVER/fribidi-$FRIBIDIVER.tar.xz"
  meson_static -Dbin=false -Ddocs=false -Dtests=false
) >"$STEPLOG" 2>&1

step harfbuzz
(
  get "harfbuzz-$HARFBUZZVER.tar.xz" \
      "$GH/harfbuzz/harfbuzz/releases/download/$HARFBUZZVER/harfbuzz-$HARFBUZZVER.tar.xz"
  meson_static -Dtests=disabled -Ddocs=disabled -Dutilities=disabled \
    -Dfreetype=enabled -Dcoretext=disabled \
    -Dglib=disabled -Dgobject=disabled -Dicu=disabled -Dcairo=disabled
) >"$STEPLOG" 2>&1

# no fontconfig and no CoreText here: libass has no system font provider,
# so give the subtitles filter fontsdir= (and drawtext fontfile=)
step libass
(
  get "libass-$LIBASSVER.tar.xz" \
      "$GH/libass/libass/releases/download/$LIBASSVER/libass-$LIBASSVER.tar.xz"
  meson_static -Dfontconfig=disabled -Dcoretext=disabled -Drequire-system-font-provider=false
) >"$STEPLOG" 2>&1

# =============================================================================
# Other
# =============================================================================

step snappy
(
  get "snappy-$SNAPPYVER.tar.gz" "$GH/google/snappy/archive/refs/tags/$SNAPPYVER.tar.gz"
  cmake_static -DSNAPPY_BUILD_TESTS=OFF -DSNAPPY_BUILD_BENCHMARKS=OFF
) >"$STEPLOG" 2>&1

step zmq
(
  get "zeromq-$ZMQVER.tar.gz" "$GH/zeromq/libzmq/releases/download/v$ZMQVER/zeromq-$ZMQVER.tar.gz"
  # old compiler complaint; does nothing once upstream has fixed it
  perl -pi -e 's/stats_proxy stats = \{0\};/stats_proxy stats = {};/g' src/proxy.cpp
  autotools --without-docs --disable-Werror --disable-libbsd --disable-libunwind
) >"$STEPLOG" 2>&1

# OpenSSL for https:// (the Mac build uses SecureTransport). Its settings
# directory is the system's, so it finds the distribution's CA certificates.
step openssl
(
  get "openssl-$OPENSSLVER.tar.gz" \
      "$GH/openssl/openssl/releases/download/openssl-$OPENSSLVER/openssl-$OPENSSLVER.tar.gz"
  ssldir=/etc/ssl
  [[ -d /etc/pki/tls ]] && ssldir=/etc/pki/tls      # Fedora, RHEL
  ./Configure --prefix="$TARGET" --libdir=lib --openssldir="$ssldir" no-shared no-tests
  make -j"$JOBS"
  make install_sw
) >"$STEPLOG" 2>&1

# =============================================================================
# ffmpeg, ffprobe
# =============================================================================

# -lstdc++ for the C++ libraries (x265, snappy, zmq, openal); -ldl and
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
fi

step ffmpeg
(
  clone ffmpeg "https://git.ffmpeg.org/ffmpeg.git"
  ./configure --prefix="$TARGET" \
    --pkg-config-flags=--static \
    --disable-shared --enable-static \
    --extra-cflags="-I$TARGET/include" \
    --extra-ldflags="-L$TARGET/lib -static-libgcc" \
    --extra-libs="$EXTRA_LIBS" \
    --enable-gpl --enable-version3 --enable-nonfree \
    --disable-autodetect --enable-iconv \
    --enable-openssl \
    --enable-pthreads --enable-gray \
    --disable-ffplay \
    --enable-libmp3lame --enable-libvorbis --enable-libtheora \
    --enable-libx264 --enable-libx265 --enable-libxvid \
    --enable-libspeex --enable-libopus --enable-libgsm \
    --enable-libopencore-amrnb --enable-libopencore-amrwb --enable-libvo-amrwbenc \
    --enable-libvpx --enable-libaom --enable-libdav1d --enable-libsvtav1 \
    --enable-libtwolame --enable-libfdk-aac \
    --enable-openal --enable-libzmq --enable-libsnappy \
    --enable-libsoxr --enable-libvidstab \
    --enable-libass --enable-libfreetype --enable-libfribidi --enable-libharfbuzz \
    --enable-libzimg --enable-libwebp --enable-libvmaf \
    --enable-bzlib --enable-zlib ||
    { echo "--- end of ffbuild/config.log:"; tail -n 30 ffbuild/config.log; exit 1; }
  make -j"$JOBS"
) >"$STEPLOG" 2>&1

# =============================================================================
# Check and install
# =============================================================================

FFSRC="$SANDBOX/src/ffmpeg"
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
# finish() removes the work directory
