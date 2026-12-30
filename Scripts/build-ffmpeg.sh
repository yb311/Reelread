#!/bin/bash
# Builds Tools/ffmpeg, the converter inside the app, for Apple silicon and using nothing but
# system libraries. Only needed to update it. FFmpeg is built under the LGPL
# (no --enable-gpl), dav1d (AV1) is BSD.
# Needs Xcode, and `meson` and `ninja` on the PATH.
# Usage: Scripts/build-ffmpeg.sh [work folder]
set -euo pipefail

FFMPEG=8.1.4 FFMPEG_SHA=8155bdaf6640bfcec206d543a152832d1737a225eb64edf7d9e4f912f0f04bac
DAV1D=1.5.5  DAV1D_SHA=ca96b1d0ba3f01f55de7231d775892b64994ba061aaeeaaa4f662a390b3abf9e
TARGET=15.0

tools=$(cd "$(dirname "$0")/.." && pwd)/Tools
work=${1:-$(mktemp -d)}
mkdir -p "$work" "$tools"
cd "$work"

fetch() {
    [ -f "$2" ] || curl -fL -o "$2" "$1"
    echo "$3  $2" | shasum -a 256 -c -
    tar xf "$2"
}
fetch "https://ffmpeg.org/releases/ffmpeg-$FFMPEG.tar.xz" "ffmpeg-$FFMPEG.tar.xz" $FFMPEG_SHA
fetch "https://downloads.videolan.org/pub/videolan/dav1d/$DAV1D/dav1d-$DAV1D.tar.xz" "dav1d-$DAV1D.tar.xz" $DAV1D_SHA

build() {
    local arch=$1 family=$2 out="$work/$1" flags="-arch $1 -mmacosx-version-min=$TARGET"
    rm -rf "$out" && mkdir -p "$out/ffmpeg" "$out/bin"
    cat > "$out/cross.ini" <<INI
[binaries]
c = ['clang', '-arch', '$arch']
ar = 'ar'
strip = 'strip'
[built-in options]
c_args = ['-mmacosx-version-min=$TARGET']
c_link_args = ['-mmacosx-version-min=$TARGET']
[host_machine]
system = 'darwin'
cpu_family = '$family'
cpu = '$arch'
endian = 'little'
INI
    meson setup "$out/dav1d" "dav1d-$DAV1D" --cross-file "$out/cross.ini" --prefix "$out/prefix" --libdir lib \
        --buildtype release --default-library static -Denable_tools=false -Denable_tests=false
    ninja -C "$out/dav1d" install
    # Stands in for pkg-config, which macOS does not have. dav1d is the only package asked for.
    cat > "$out/bin/pkg-config" <<SH
#!/bin/sh
case "\$*" in
    *dav1d*) case "\$*" in
        *--cflags*) echo "-I$out/prefix/include" ;;
        *--libs*) echo "-L$out/prefix/lib -ldav1d" ;;
        *--modversion*) echo "$DAV1D" ;;
    esac ;;
    *--version*) echo 1 ;;
    *) exit 1 ;;
esac
SH
    chmod +x "$out/bin/pkg-config"
    (cd "$out/ffmpeg" && "$work/ffmpeg-$FFMPEG/configure" \
        --arch="$arch" --target-os=darwin --enable-cross-compile --cc=clang --pkg-config="$out/bin/pkg-config" \
        --extra-cflags="$flags" --extra-ldflags="$flags" \
        --disable-autodetect --enable-videotoolbox --enable-zlib --enable-bzlib --enable-libdav1d \
        --disable-network --disable-avdevice --disable-doc --disable-debug --disable-ffplay --disable-ffprobe \
        --disable-encoders --enable-encoder=h264_videotoolbox,aac \
        --disable-muxers --enable-muxer=mp4,matroska \
        --disable-protocols --enable-protocol=file,pipe \
        --disable-filters --enable-filter=scale,format,fps,null,anull,aformat,aresample,transpose,hflip,vflip,rotate,setsar,yadif \
        > configure.log && make -j"$(sysctl -n hw.ncpu)" ffmpeg > make.log 2>&1 || { tail -20 configure.log make.log; exit 1; })
    strip "$out/ffmpeg/ffmpeg"
}
build arm64 aarch64

cp arm64/ffmpeg/ffmpeg "$tools/ffmpeg"
codesign --force --sign - "$tools/ffmpeg"
{
    echo "Reelread contains FFmpeg $FFMPEG (https://ffmpeg.org), licensed under the GNU Lesser General"
    echo "Public License 2.1 or later, and dav1d $DAV1D (https://code.videolan.org/videolan/dav1d), licensed under"
    echo "the BSD 2-clause license. FFmpeg runs as a separate program, Contents/MacOS/ffmpeg, and can be replaced."
    echo "Neither was changed. Source code: https://ffmpeg.org/releases/ffmpeg-$FFMPEG.tar.xz and"
    echo "https://downloads.videolan.org/pub/videolan/dav1d/$DAV1D/dav1d-$DAV1D.tar.xz"
    echo "Build script: Scripts/build-ffmpeg.sh"
    printf '\n\n===== dav1d =====\n\n'; cat "dav1d-$DAV1D/COPYING"
    printf '\n\n===== FFmpeg =====\n\n'; cat "ffmpeg-$FFMPEG/COPYING.LGPLv2.1"
} > "$tools/Licenses.txt"
otool -L "$tools/ffmpeg"
ls -l "$tools"
