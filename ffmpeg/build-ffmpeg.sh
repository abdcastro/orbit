#!/bin/zsh
# Builds the LGPL ffmpeg that ships inside Orbit.app, from source, for both chips.
#
#   ./build-ffmpeg.sh <folder with the archives in sources.txt> <empty work folder>
#
# Needs the Command Line Tools and Python 3.10+ (PYTHON=… to choose one). nasm, meson and ninja are
# built or run from their sources too, so nothing is installed. Result: <work>/ffmpeg (universal).
# No --enable-gpl, --enable-version3 or --enable-nonfree: the result is LGPL 2.1 or later.
set -euo pipefail
HERE=${0:A:h}; DL=${1:A}; mkdir -p "$2"; W=${2:A}
PY=${PYTHON:-/opt/homebrew/bin/python3}
J=$(sysctl -n hw.ncpu); MIN=26.0
[[ $W != *" "* ]] || { echo "The work folder's path can't contain spaces."; exit 1 }
(cd "$DL" && awk '{print $1"  "$2}' "$HERE/sources.txt" | shasum -a 256 -c -)
export PATH=/usr/bin:/bin:/usr/sbin:/sbin MACOSX_DEPLOYMENT_TARGET=$MIN
mkdir -p "$W/tools" "$W/log"
step() { echo "== $1" }
unpack() { mkdir -p "$2"; tar -xf "$DL/$1" -C "$2" --strip-components 1 }   # archive, folder
run() { local l="$W/log/$1.log"; shift; "$@" > "$l" 2>&1 || { echo "failed: $l"; tail -25 "$l"; exit 1 } }

# Build tools (for this Mac)
if [[ ! -x $W/tools/nasm ]]; then step "nasm"
    unpack nasm-3.02.tar.xz "$W/t/nasm"; cd "$W/t/nasm"
    run nasm-configure ./configure; run nasm-make make -j$J nasm; cp nasm "$W/tools/"
fi
if [[ ! -x $W/tools/ninja ]]; then step "ninja"
    unpack ninja-1.13.2.tar.gz "$W/t/ninja"; cd "$W/t/ninja"
    run ninja "$PY" configure.py --bootstrap; cp ninja "$W/tools/"
fi
[[ -d $W/t/meson ]] || unpack meson-1.12.1.tar.gz "$W/t/meson"
cp "$HERE/pkg-config" "$W/tools/"   # LAME won't configure without one
export PATH="$W/tools:$PATH"

for arch in arm64 x86_64; do
    S="$W/$arch/src"; P="$W/$arch/out"; mkdir -p "$S" "$P"
    cpu=$arch; [[ $arch == arm64 ]] && cpu=aarch64
    HOST="--host=$cpu-apple-darwin"
    CF="-arch $arch -mmacosx-version-min=$MIN -O2"
    export CC="clang -arch $arch" CXX="clang++ -arch $arch" CFLAGS="$CF" CXXFLAGS="$CF" LDFLAGS="-arch $arch -mmacosx-version-min=$MIN"
    export PKG_CONFIG_LIBDIR="$P/lib/pkgconfig"
    STATIC=(--prefix="$P" --disable-shared --enable-static)
    lib() {   # name, archive, configure options…
        local n=$1 a=$2; shift 2
        [[ -f $P/.$n ]] && return 0
        step "$arch $n"; unpack $a "$S/$n"; cd "$S/$n"
        [[ $n == vorbis ]] && sed -i '' 's/-force_cpusubtype_ALL//g' configure
        run $arch-$n-configure ./configure "$@"
        run $arch-$n-make make -j$J; run $arch-$n-install make install; touch "$P/.$n"
    }
    lib lame lame-4.0.tar.gz $HOST $STATIC --disable-frontend --disable-decoder --disable-gtktest
    lib ogg libogg-1.3.6.tar.gz $HOST $STATIC
    lib vorbis libvorbis-1.3.7.tar.xz $HOST $STATIC --with-ogg="$P" --disable-oggtest --disable-docs --disable-examples
    lib opus opus-1.6.1.tar.gz $HOST $STATIC --disable-doc --disable-extra-programs
    # libvpx's newest named target is darwin24; the deployment target is set by the flags above.
    # libvpx and ffmpeg write their configure options into the binary, so theirs use paths relative to
    # their source folder (../../out is $P) and nothing about this Mac ends up in the app.
    lib vpx libvpx-1.17.0.tar.gz --target=$arch-darwin24-gcc --prefix=../../out --disable-shared --enable-static --enable-pic \
        --disable-examples --disable-tools --disable-docs --disable-unit-tests --enable-vp9-highbitdepth

    if [[ ! -f $P/.dav1d ]]; then step "$arch dav1d"
        unpack dav1d-1.5.5.tar.bz2 "$S/dav1d"; cd "$S/dav1d"
        cat > "$S/cross.ini" <<INI
[binaries]
c = ['clang', '-arch', '$arch']
ar = 'ar'
strip = 'strip'
nasm = '$W/tools/nasm'
[built-in options]
c_args = ['-mmacosx-version-min=$MIN']
c_link_args = ['-mmacosx-version-min=$MIN']
[host_machine]
system = 'darwin'
cpu_family = '$cpu'
cpu = '$cpu'
endian = 'little'
INI
        CC=clang CXX=clang++ CFLAGS= CXXFLAGS= LDFLAGS= run $arch-dav1d-setup "$PY" "$W/t/meson/meson.py" setup b --cross-file "$S/cross.ini" \
            --prefix="$P" --libdir=lib --buildtype=release --default-library=static -Denable_tools=false -Denable_tests=false
        run $arch-dav1d-make ninja -C b; run $arch-dav1d-install "$PY" "$W/t/meson/meson.py" install -C b --no-rebuild; touch "$P/.dav1d"
    fi

    if [[ ! -f $P/.ffmpeg ]]; then step "$arch ffmpeg"
        rm -rf "${S:?}/ffmpeg"; unpack ffmpeg-9.1.tar.xz "$S/ffmpeg"; cd "$S/ffmpeg"
        unset CFLAGS CXXFLAGS LDFLAGS
        run $arch-ffmpeg-configure ./configure --prefix=/nonexistent --arch=$arch --target-os=darwin --enable-cross-compile \
            --cc="clang -arch $arch" --host-cc=clang --pkg-config-flags=--static \
            --extra-cflags="-mmacosx-version-min=$MIN -I../../out/include" --extra-ldflags="-mmacosx-version-min=$MIN -L../../out/lib" \
            --disable-autodetect --disable-doc --disable-debug --disable-ffplay --disable-ffprobe --disable-network --disable-devices \
            --enable-videotoolbox --enable-audiotoolbox --enable-zlib --enable-bzlib \
            --enable-libmp3lame --enable-libvorbis --enable-libopus --enable-libvpx --enable-libdav1d \
            --disable-protocols --enable-protocol=file,pipe \
            --disable-encoders --enable-encoder='aac,aac_at,alac,flac,gif,h264_videotoolbox,libmp3lame,libopus,libvorbis,libvpx_vp8,libvpx_vp9,mpeg4,pcm_*,wmav2,wmv2,wrapped_avframe' \
            --disable-muxers --enable-muxer='adts,aiff,asf,avi,flac,gif,ipod,matroska,mov,mp3,mp4,null,ogg,opus,pcm_f32le,wav,webm'
        run $arch-ffmpeg-make make -j$J ffmpeg; cp ffmpeg "$P/ffmpeg"; cp ffbuild/config.log "$W/log/$arch-ffmpeg-config.log"; touch "$P/.ffmpeg"
    fi
done
lipo -create "$W/arm64/out/ffmpeg" "$W/x86_64/out/ffmpeg" -output "$W/ffmpeg"; strip -x "$W/ffmpeg"
codesign --force --sign - "$W/ffmpeg"
ls -l "$W/ffmpeg"; lipo -archs "$W/ffmpeg"
