#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 swiv
#
# build-ffmpeg-macos.sh — build static ffmpeg, ffprobe and ffplay (git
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
#
# ffmpeg, x264, x265, libvpx, aom, SVT-AV1 and dav1d are shallow git clones
# of master on every run; everything else is a release tarball.
#
# Each step logs to logs/NAME.log on the RAM disk. If a step fails, the end
# of its log is shown before the RAM disk is ejected.

set -euo pipefail

RAMDISK_SIZE="${RAMDISK_SIZE:-4GiB}"
OUTDIR="${OUTDIR:-/tmp}"
KEEP_ON_FAILURE="${KEEP_ON_FAILURE:-0}"
TLS="${TLS:-securetransport}"
[[ $TLS == securetransport || $TLS == openssl ]] ||
  { echo "TLS must be securetransport or openssl"; exit 1; }
LIBASS_EMOJI="${LIBASS_EMOJI:-0}"
SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
[[ $LIBASS_EMOJI != 1 || -f $SCRIPTDIR/patches/libass/fixlibass.py ]] ||
  { echo "LIBASS_EMOJI=1 needs patches/libass/fixlibass.py next to this script"; exit 1; }

# build tools
PKGCONFVER=3.0.11     # builds with meson since 3.x
MESONVER=1.11.2       # 1.12+ needs Python 3.10; Xcode has 3.9
NINJAVER=1.13.2
CMAKEVER=4.5.2
M4VER=1.4.21          # macOS's m4 is too old for autoconf
AUTOCONFVER=2.73      # autotools only for zimg, which ships no configure
AUTOMAKEVER=1.20
LIBTOOLVER=2.6.2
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
OPENALVER=1.25.1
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
OPENSSLVER=3.5.10     # only with TLS=openssl; 3.5 is the LTS series
SDL2VER=2.32.10       # for ffplay

[[ $(uname) == Darwin ]] || { echo "this script is for macOS"; exit 1; }
[[ $(uname -m) == arm64 ]] ||
  { echo "this script is for Apple Silicon (on Intel, x264, x265 and others need nasm)"; exit 1; }

# =============================================================================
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
mkdir -p dl src logs

# =============================================================================
# Build environment: base system + what this script builds, nothing else
# =============================================================================

TARGET="$SANDBOX/support"
mkdir -p "$TARGET/bin" "$TARGET/lib/pkgconfig" "$TARGET/include"
JOBS="$(sysctl -n hw.ncpu)"
export PATH="$TARGET/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export CC=clang CXX=clang++
export CFLAGS="-O2" CXXFLAGS="-O2"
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

# get FILE URL [DIR] — download FILE onto the RAM disk, unpack it there and
# cd into it. DIR defaults to the file name without .tar.*
get() {
  local file=$1 url=$2 dir=${3:-${1%.tar.*}}
  curl -fsSL --retry 3 --retry-delay 5 --connect-timeout 30 \
    --speed-limit 1024 --speed-time 60 -o "$SANDBOX/dl/$file" "$url"
  tar xf "$SANDBOX/dl/$file" -C "$SANDBOX/src"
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
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 "$@"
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
  # macOS has zlib and bzip2 but no .pc files for them; other .pc files
  # list zlib, and pkg-config --static rejects them without one
  printf '%s\n' "Name: zlib" "Description: zlib (macOS)" "Version: 1.2.12" \
    "Libs: -lz" "Cflags:" >"$TARGET/lib/pkgconfig/zlib.pc"
  printf '%s\n' "Name: bzip2" "Description: bzip2 (macOS)" "Version: 1.0.8" \
    "Libs: -lbz2" "Cflags:" >"$TARGET/lib/pkgconfig/bzip2.pc"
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

# m4, autoconf, automake, libtool: only zimg needs them. GNU libtool is
# installed as glibtool/glibtoolize so it never hides Apple's /usr/bin/libtool.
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
  ./configure --prefix="$TARGET" --program-prefix=g
  make -j"$JOBS"
  make install
) >"$STEPLOG" 2>&1
export LIBTOOLIZE=glibtoolize LIBTOOL=glibtool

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
  perl -pi -e 's/-force_cpusubtype_ALL//g' configure    # clang rejects it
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
  make -j"$JOBS"
  make install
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

# OpenAL Soft is C++; ffmpeg needs -lstdc++ and the CoreAudio frameworks
# to link it statically (EXTRA_LIBS below)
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
# picks the bit depth at runtime), then merge the three archives with libtool.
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
      -DCMAKE_POLICY_VERSION_MINIMUM=3.5 "$@"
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
  # one archive with all three; cmake --install then installs this one
  mv _build8/libx265.a _build8/libx265_main.a
  libtool -static -o _build8/libx265.a \
    _build8/libx265_main.a _build8/libx265_main10.a _build8/libx265_main12.a
  cmake --install _build8
  # A shallow clone has no tags, so x265 cannot work out its version and
  # writes no x265.pc. Write one; x265 is C++, hence -lc++.
  if [[ ! -f $TARGET/lib/pkgconfig/x265.pc ]]; then
    cat >"$TARGET/lib/pkgconfig/x265.pc" <<EOF
prefix=$TARGET
libdir=\${prefix}/lib
includedir=\${prefix}/include
Name: x265
Description: H.265/HEVC video encoder (8, 10 and 12 bit)
Version: 4.1
Libs: -L\${libdir} -lx265
Libs.private: -lc++ -lpthread
Cflags: -I\${includedir}
EOF
  fi
) >"$STEPLOG" 2>&1

step vpx
(
  clone libvpx "https://chromium.googlesource.com/webm/libvpx"
  ./configure --prefix="$TARGET" --disable-shared --enable-static \
    --enable-vp8 --enable-vp9 \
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
  echo "# no SSE on arm64" >CMakeModules/FindSSE.cmake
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
    -Dfreetype=enabled -Dcoretext=enabled \
    -Dglib=disabled -Dgobject=disabled -Dicu=disabled -Dcairo=disabled
) >"$STEPLOG" 2>&1

# LIBASS_EMOJI=1: route emoji and symbols in libass's CoreText font fallback
# to Noto Emoji (written for libass 0.17.5; needs the font installed)
step libass
(
  get "libass-$LIBASSVER.tar.xz" \
      "$GH/libass/libass/releases/download/$LIBASSVER/libass-$LIBASSVER.tar.xz"
  [[ $LIBASS_EMOJI != 1 ]] || python3 "$SCRIPTDIR/patches/libass/fixlibass.py"
  meson_static -Dfontconfig=disabled -Dcoretext=enabled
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
  # old clang complaint; does nothing once upstream has fixed it
  perl -pi -e 's/stats_proxy stats = \{0\};/stats_proxy stats = {};/g' src/proxy.cpp
  autotools --without-docs --disable-Werror
) >"$STEPLOG" 2>&1

# SDL2: the window and sound output of ffplay
step sdl2
(
  get "SDL2-$SDL2VER.tar.gz" \
      "$GH/libsdl-org/SDL/releases/download/release-$SDL2VER/SDL2-$SDL2VER.tar.gz"
  ./configure --prefix="$TARGET" --disable-shared --enable-static \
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
    get "openssl-$OPENSSLVER.tar.gz" \
        "$GH/openssl/openssl/releases/download/openssl-$OPENSSLVER/openssl-$OPENSSLVER.tar.gz"
    ./Configure --prefix="$TARGET" --libdir=lib --openssldir=/etc/ssl no-shared no-tests
    make -j"$JOBS"
    make install_sw
  ) >"$STEPLOG" 2>&1
fi

# =============================================================================
# ffmpeg, ffprobe, ffplay
# =============================================================================

# -lstdc++ for the C++ libraries (x265, snappy, zmq, openal); OpenAL Soft
# also needs the CoreAudio frameworks when it is linked statically
EXTRA_LIBS="-lstdc++ -logg -lvorbis -framework CoreAudio -framework AudioToolbox -framework CoreFoundation"

# the two cannot be combined
if [[ $TLS == openssl ]]; then
  tls_flags=(--enable-openssl --disable-securetransport)
else
  tls_flags=(--enable-securetransport --disable-openssl)
fi

step ffmpeg
(
  clone ffmpeg "https://git.ffmpeg.org/ffmpeg.git"
  ./configure --prefix="$TARGET" \
    --pkg-config-flags=--static \
    --disable-shared --enable-static \
    --extra-cflags="-I$TARGET/include" \
    --extra-ldflags="-L$TARGET/lib" \
    --extra-libs="$EXTRA_LIBS" \
    --enable-gpl --enable-version3 --enable-nonfree \
    --enable-videotoolbox --enable-audiotoolbox \
    "${tls_flags[@]}" \
    --enable-pthreads --enable-gray \
    --enable-ffplay --enable-sdl2 \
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
# finish() ejects the RAM disk
