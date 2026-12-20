# ffmpeg-static-build-script

Shell scripts that build static `ffmpeg` and `ffprobe` (and `ffplay` on
macOS) from source, from FFmpeg's git master, with about 30 codec, filter
and subtitle libraries. This repository holds the scripts only, no
binaries: you build them yourself.

| Script | Platform | Builds | Builds in | Puts the binaries in |
|---|---|---|---|---|
| `build-ffmpeg-macos.sh` | macOS on Apple Silicon | ffmpeg, ffprobe, ffplay | a RAM disk | `/tmp` |
| `build-ffmpeg-linux.sh` | Linux on x86_64 or aarch64 | ffmpeg, ffprobe | `$TMPDIR` or `/var/tmp` | `~/.local/bin` |

macOS is the primary target: `build-ffmpeg-macos.sh` is meant as an
example of one way to write a build script for ffmpeg on macOS, to use as
it is or to adapt. `build-ffmpeg-linux.sh` is a convenient derivative,
generated from it and provided in addition. It builds the same
libraries where Linux allows, but it is meant for servers and leaves some
things out on purpose (see [Known limits](#known-limits) and
[Fonts and text on Linux](#fonts-and-text-on-linux)).

Both scripts are self-contained:

- Every source is downloaded fresh on every run; nothing is cached.
- Every build tool the build needs (pkgconf, meson, ninja, CMake,
  autotools, and nasm on x86_64) is built from source as part of the run.
  Nothing comes from Homebrew or the Linux distribution, apart from the
  compiler and a few basic tools.
- The work directory (or RAM disk) is removed at the end, also when the
  build fails or you press Ctrl-C.
- Before installing, the script checks that the binaries need nothing
  beyond the operating system: on macOS only `/usr/lib` and `/System`, on
  Linux only glibc. It refuses to install them otherwise.

## Requirements

**macOS:** Apple Silicon and the Xcode command line tools
(`xcode-select --install`). The build uses a 4 GiB RAM disk.

**Linux:** gcc, g++, make, perl with its core modules, python3, git, curl,
tar, xz and binutils, plus about 4 GB of disk space for the work directory.
For example:

```
# Debian, Ubuntu
sudo apt install build-essential perl python3 git curl xz-utils
# Fedora, RHEL
sudo dnf install gcc gcc-c++ make perl-core python3 git curl xz binutils libstdc++-static
```

`libstdc++-static` (or wherever your distribution keeps `libstdc++.a`)
lets the script link the C++ library statically. Without it, the binaries
also need the system's `libstdc++.so.6`, which nearly every Linux system
has.

## Usage

```
git clone https://github.com/swiv/ffmpeg-static-build-script.git
cd ffmpeg-static-build-script
./build-ffmpeg-macos.sh      # on a Mac
./build-ffmpeg-linux.sh      # on Linux
```

Every step logs to `logs/NAME.log` in the work directory. If a step fails,
the script shows the last 40 lines of that log.

### Settings

Both scripts read these from the environment; all are optional.

| Variable | macOS | Linux | Meaning |
|---|---|---|---|
| `OUTDIR` | `/tmp` | `~/.local/bin` | where the binaries go |
| `MANDIR` | | `~/.local/share/man/man1` | where the man pages go; `MANDIR=` skips them (macOS puts them into `OUTDIR`) |
| `RAMDISK_SIZE` | `4GiB` | | size of the RAM disk |
| `WORKROOT` | | `$TMPDIR` or `/var/tmp` | where the work directory is made |
| `JOBS` | | 80% of the cores | parallel build jobs (macOS always uses all cores) |
| `KEEP_ON_FAILURE` | `0` | `0` | `1` keeps the RAM disk or work directory after a failed build |
| `TLS` | `securetransport` | | `openssl` builds OpenSSL and uses it for `https://`, see below (Linux always uses OpenSSL) |
| `LIBASS_EMOJI` | `0` | | `1` patches libass so emoji in subtitles come from Noto Emoji, see below |

`/tmp` is not the Linux default on purpose: many distributions mount it as
tmpfs, which lives in RAM and is usually limited to half of it. That is
often too small for the build.

Example:

```
WORKROOT=/data/scratch OUTDIR=~/bin JOBS=4 ./build-ffmpeg-linux.sh
```

## Testing the build

The binaries are in `OUTDIR`: `/tmp` on macOS and `~/.local/bin` on Linux,
unless you set it. Run them from there, or put that directory on your PATH.

Encode two seconds of a test picture with x265 and read the result back:

```
ffmpeg -hide_banner -f lavfi -i testsrc2=duration=2 -c:v libx265 -t 2 /tmp/t.mp4
ffprobe -hide_banner /tmp/t.mp4
```

x265's log line `build info [...] 8bit+10bit+12bit` shows that all three
bit depths are in.

Open files over https. This tests TLS and the certificate bundle:

```
ffprobe -hide_banner https://samples.ffmpeg.org/MPEG-4/video.mp4
ffprobe -hide_banner https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_fmp4/master.m3u8
```

The first is a small MP4 from the FFmpeg project. The second is one of
Apple's HLS example streams: a playlist and several segments, all over
https. Example addresses like these sometimes move; a 404 means the
address, not your build.

See which TLS library ffmpeg was built with:

```
ffmpeg -hide_banner -buildconf | grep -E 'openssl|securetransport'
```

## What is built in

| | Libraries |
|---|---|
| Video | x264, x265 (8, 10 and 12 bit in one library), libvpx (VP8, VP9), aom, SVT-AV1, dav1d, Xvid, Theora, vid.stab, WebP, zimg (zscale), VMAF |
| Audio | LAME, TwoLAME, Vorbis, Opus, Speex, fdk-aac, GSM, opencore-amr, vo-amrwbenc, soxr, OpenAL Soft |
| Text and subtitles | libass, FreeType, FriBidi, HarfBuzz, libpng |
| Other | ZeroMQ, Snappy |
| macOS only | SDL2 for ffplay; VideoToolbox, AudioToolbox and SecureTransport from the system; OpenSSL with `TLS=openssl` |
| Linux only | zlib and bzip2 (macOS has these in its base system), OpenSSL |

ffmpeg, x264, x265, libvpx, aom, SVT-AV1 and dav1d are shallow clones of
their git master; everything else is a release tarball. The versions are
set at the top of each script.

## Build times

| Machine | Time | Space used |
|---|---|---|
| a recent Apple Silicon laptop | about 9 minutes | 2.6 GiB of the 4 GiB RAM disk |
| a small Linux VM with 4 vCPUs and 8 GB of RAM | about 36 minutes | 3.5 GB of disk |

## Known limits

- **No ffplay on Linux.** The Linux script is meant for servers and
  builds no SDL2.
- **No font lookup on Linux.** There is no fontconfig, so subtitles and
  text need fonts given explicitly. See
  [Fonts and text on Linux](#fonts-and-text-on-linux).
- **No hardware or desktop devices on Linux.** ffmpeg is configured with
  `--disable-autodetect`, so it picks up nothing from the distribution: no
  ALSA, PulseAudio, X11 capture, VAAPI, VDPAU or NVENC.
- **OpenAL Soft stays on 1.24.x on Linux.** OpenAL Soft 1.25 needs the
  C++20 `<format>` header, which GCC's C++ library has only since GCC 13.
- **x265 reports "version unknown".** Its shallow clone has no tags. The
  encoder works normally.
- **No checksums.** Sources are downloaded over https, but their checksums
  are not verified.

## Fonts and text on Linux

On macOS, libass and `drawtext` find fonts through the system (CoreText).
The Linux script builds no fontconfig, on purpose: it would add more
libraries and tie the build closer to each distribution's font setup.
The price is that fonts and text are less convenient on Linux, and the
behaviour can be surprising if you are used to a distribution's ffmpeg:

- **`subtitles=movie.srt` alone is likely to render no text.** libass
  has no way to find a font, so expect at most a warning about a missing
  fallback font. Pointing it at a folder of fonts should help:

  ```
  ffmpeg -i in.mp4 -vf "subtitles=movie.srt:fontsdir=/usr/share/fonts/truetype/dejavu:force_style='FontName=DejaVu Sans'" out.mp4
  ```

  libass should then load the fonts in that folder and match the font
  names in the subtitle styles against them. SRT subtitles get ffmpeg's
  default style, which asks for Arial, hence `force_style` to name a font
  that is there. For ASS subtitles, the fonts their styles name should be
  in the folder.
- **Fonts embedded in the file should work as they are.** Matroska files
  with ASS subtitles often carry their fonts as attachments, which the
  `subtitles` filter hands to libass.
- **`drawtext` always needs `fontfile=`.** It cannot look fonts up by name
  (`font=`):

  ```
  ffmpeg -i in.mp4 -vf "drawtext=fontfile=/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf:text='Hello'" out.mp4
  ```

Font paths differ between distributions; `fc-list` (if installed) or
`find /usr/share/fonts -name '*.ttf'` shows what you have. The examples
above follow from how libass and ffmpeg behave without fontconfig; they
have not been tried with every kind of subtitle file.

## OpenSSL instead of SecureTransport on macOS

By default, ffmpeg on macOS uses Apple's SecureTransport for `https://` and
other TLS connections, so the macOS script builds no OpenSSL. Apple has
deprecated SecureTransport, and it does not support TLS 1.3, so servers
that accept only TLS 1.3 cannot be reached with it. ffmpeg's configure
itself recommends OpenSSL instead.

```
TLS=openssl ./build-ffmpeg-macos.sh
```

builds OpenSSL (the 3.5 long-term support series, `OPENSSLVER`) and
configures ffmpeg with `--enable-openssl` in place of
`--enable-securetransport`. The two cannot be combined.

What changes:

- **TLS 1.3:** supported, and TLS behaves the same as in the Linux build.
- **Certificates:** OpenSSL does not use the macOS Keychain. It reads the
  certificate bundle macOS keeps in `/etc/ssl/cert.pem`. Certificates you
  added to the Keychain yourself, such as a company's own CA, are not seen.
  ffmpeg's `ca_file` option can point to another bundle.
- **Build:** OpenSSL is one more library built from source. On a recent
  Apple Silicon laptop the build took about half a minute longer and used
  2.9 instead of 2.6 GiB of the RAM disk.
- **License:** none. OpenSSL 3 is under the Apache License 2.0, which ffmpeg
  accepts together with the GPL through `--enable-version3`. The scripts
  already set that.

## Emoji in subtitles on macOS

With `LIBASS_EMOJI=1`, the macOS script runs `patches/libass/fixlibass.py`
on the libass sources before building them. The patch changes libass's
CoreText font fallback: when a subtitle font lacks a character from U+2000
up (emoji, symbols, variation selectors), it is taken from Noto Emoji
instead of whatever font CoreText would pick. Emoji pairs then stay
together and render consistently. Chinese, Japanese and Korean text is
left to CoreText's normal fallback, because Noto Emoji has no CJK glyphs.

```
LIBASS_EMOJI=1 ./build-ffmpeg-macos.sh
```

- **Font:** the patch needs the Noto Emoji font installed (for example
  from Google Fonts). Without it, those characters may render as boxes.
- **Version:** written for libass 0.17.5. If a newer libass changes
  `libass/ass_coretext.c`, check that the patch still applies.
- **Debugging:** with `LIBASS_SHIELD_DEBUG=1` in the environment, ffmpeg
  prints every character that still goes to CoreText's own fallback.
- **Linux:** not available. libass has no CoreText there.

## Fixes to upstream sources

Some libraries need a small change to build here. Most are commented in
the scripts; once upstream has fixed something, the line can go.

| Library | Change | Why |
|---|---|---|
| all CMake projects | `-DCMAKE_POLICY_VERSION_MINIMUM=3.5` | CMake 4 refuses projects that declare an older minimum version |
| pkgconf | option names read from the release's meson options file | they have changed between releases |
| GNU libtool (macOS) | installed as `glibtool`, `glibtoolize` | so it never hides Apple's `/usr/bin/libtool` |
| libvorbis (macOS) | `-force_cpusubtype_ALL` removed from `configure` | clang rejects it |
| LAME | `--disable-decoder` | LAME 4's decoder needs libmpg123; ffmpeg decodes MP3 itself |
| gsm | install paths in its Makefile; `-fPIC` on Linux | plain Makefile with fixed paths and flags |
| fribidi | built with meson, library only | the autotools build wants help2man for its man page |
| x265 | `cmake_policy(SET CMPxxxx OLD)` lines removed | CMake 4 refuses removed policies |
| x265 | `x265.pc` written by the script | a shallow clone has no tags, so x265 writes none |
| vid.stab | its SSE check skipped on arm64 | there is no SSE on arm64 |
| zimg | `autoreconf -fi` first | the GitHub tarball has no `configure` |
| Xvid | library and header installed by hand | its `make install` also installs a shared library |
| ZeroMQ | `stats = {0}` changed to `stats = {}` in `src/proxy.cpp`; `--disable-Werror` | an old warning that clang treats as an error |
| SDL2 (macOS) | `-Werror=declaration-after-statement` removed from its Makefile | it breaks the build with current clang |
| OpenAL Soft (Linux) | kept on 1.24.x | 1.25 needs C++20 `<format>`, GCC 13 or newer |
| libass (Linux) | `-Drequire-system-font-provider=false` | there is no fontconfig and no CoreText |

## Licensing

The scripts are licensed under the GNU General Public License, version 2
or (at your option) any later version. See [LICENSE](LICENSE).

The binaries they build are a separate matter. ffmpeg is configured with
`--enable-gpl --enable-version3 --enable-nonfree`. `--enable-nonfree` is
needed for fdk-aac, whose license is incompatible with the GPL. **Binaries
built with fdk-aac may be used, but not passed on to anyone.**

### Building a "free" version

To build binaries you may pass on, remove fdk-aac. In
`build-ffmpeg-macos.sh` and in `build-ffmpeg-linux.sh` (or in the macOS
script before you regenerate the Linux one, see below):

1. Delete the `step fdk-aac` block (and, if you like, the `FDKAACVER=` line).
2. Remove `--enable-libfdk-aac` and `--enable-nonfree` from the ffmpeg
   `./configure` call.

Keep `--enable-gpl` and `--enable-version3`. ffmpeg needs `--enable-version3`
for opencore-amr, vo-amrwbenc and, on Linux, OpenSSL 3. The resulting
binaries are licensed under the GPL, version 3. You may pass them on under
its terms, which include offering the corresponding source code. For AAC
encoding, ffmpeg's own `aac` encoder remains available.

## How the Linux script is made

`build-ffmpeg-linux.sh` is generated from `build-ffmpeg-macos.sh` by
`tools/make-linux-ffmpeg-build.py`. Don't edit the Linux script by hand;
change the macOS script (or the generator), then run:

```
tools/make-linux-ffmpeg-build.py
```

The generator applies a fixed list of edits: no ffplay, a work directory
instead of the RAM disk, zlib, bzip2 and nasm added, OpenSSL always on, and
the Apple-only parts dropped. The versions come from the macOS script, with
two exceptions: the Linux-only additions have their own versions in the
generator, and OpenAL Soft stays on 1.24.3 (see Known limits). Nothing is
looked up on the network.

Each edit must match the macOS script exactly once. If the macOS script has
changed so that one no longer does, the generator writes nothing and names
the edit to adjust.
