#!/bin/bash
# Builds the video decoder (libmpv with FFmpeg) that lib/ui/mpv.dart loads: LGPL parts only, without network
# support, and only with the formats previews offer. Android and macOS use the system's own player instead.
#   tool/libmpv.sh          for Linux, into linux/libmpv
#   tool/libmpv.sh windows  for Windows, into windows/libmpv, from Linux
# Needs git, gcc, g++, make, meson 1.3 or later, ninja, nasm, pkg-config and python3-jinja2. For Linux also the headers of
# freetype, fribidi and harfbuzz (all three come with GTK), zlib and libpulse. For Windows also mingw-w64.
# To update: change a tag and its commit together.
set -euo pipefail
cd "$(dirname "$0")/.."
target=${1:-linux} out=$PWD/${1:-linux}/libmpv stamp=$(sha256sum < tool/libmpv.sh)
if [[ "$(cat "$out/stamp" 2>/dev/null)" == "$stamp" ]]; then echo "libmpv is up to date"; exit; fi
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT; cd "$work"

get() { # directory, address, tag, commit
  git -c advice.detachedHead=false clone -q --depth 1 -b "$3" --recurse-submodules --shallow-submodules "$2" "$1"
  [[ "$(git -C "$1" rev-parse HEAD)" == "$4" ]] || { echo "$2 $3 is not commit $4" >&2; exit 1; }
}
jobs=()
get dav1d https://code.videolan.org/videolan/dav1d.git 1.6.0 fea5342874fecce9020b0580073962b1e4999b15 & jobs+=($!)
get libass https://github.com/libass/libass.git 0.17.5 4a05d8127f525943ebf45fdc6497c9e665947f0d & jobs+=($!)
get libplacebo https://code.videolan.org/videolan/libplacebo.git v7.387.0 275f7dea27924cdd34ab2e6c20e448b6bc4fab65 & jobs+=($!)
get ffmpeg https://github.com/FFmpeg/FFmpeg.git n9.1 74e4393595cf2b5857f0da925c4e0dd74ea306e5 & jobs+=($!)
get mpv https://github.com/mpv-player/mpv.git v0.42.0 b0841e8c4d156b8403dc1876c4cbd9011eb583f3 & jobs+=($!)
if [[ $target == windows ]]; then
  get zlib https://github.com/madler/zlib.git v1.4 99623ef7097352da7993ba614161fd6a311e046e & jobs+=($!)
  get freetype https://github.com/freetype/freetype.git VER-2-15-0 37515cf56ba3349656049edbed89ffc6f6466f2d & jobs+=($!)
  get fribidi https://github.com/fribidi/fribidi.git v1.0.18 15393e4937aa95bcf865d92143735746aeb654fa & jobs+=($!)
  get harfbuzz https://github.com/harfbuzz/harfbuzz.git 15.2.0 ed51d202cfd0c29372d3ee056eb0dc715688a410 & jobs+=($!)
fi
for job in "${jobs[@]}"; do wait "$job"; done

cross=() ffcross=()
if [[ $target == windows ]]; then
  prefix=x86_64-w64-mingw32
  cat > cross.txt <<EOF
[binaries]
c = '$prefix-gcc'
cpp = '$prefix-g++'
ar = '$prefix-ar'
strip = '$prefix-strip'
dlltool = '$prefix-dlltool'
windres = '$prefix-windres'
pkg-config = 'pkg-config'
[host_machine]
system = 'windows'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
EOF
  cross=(--cross-file "$work/cross.txt")
  ffcross=(--enable-cross-compile --arch=x86_64 --target-os=mingw32 --cross-prefix=$prefix- --pkg-config=pkg-config --pkg-config-flags=--static)
  export PKG_CONFIG_LIBDIR=$work/prefix/lib/pkgconfig
else
  export PKG_CONFIG_PATH=$work/prefix/lib/pkgconfig:${PKG_CONFIG_PATH:-}
fi
build() { # directory, options: a static library in the work folder
  meson setup "$1/build" "$1" "${cross[@]}" --prefix="$work/prefix" --libdir=lib --buildtype=release --default-library=static -Db_staticpic=true "${@:2}"
  ninja -C "$1/build" install
}
if [[ $target == windows ]]; then
  make -C zlib -f win32/Makefile.gcc -j"$(nproc)" PREFIX=$prefix- install INCLUDE_PATH="$work/prefix/include" LIBRARY_PATH="$work/prefix/lib" BINARY_PATH="$work/prefix/bin"
  build freetype -Dauto_features=disabled -Dzlib=disabled
  build fribidi -Ddocs=false -Dbin=false -Dtests=false
  build harfbuzz -Dauto_features=disabled -Dtests=disabled -Dutilities=disabled -Ddocs=disabled
fi
build dav1d -Denable_tools=false -Denable_tests=false
build libass -Dfontconfig=disabled -Ddirectwrite=disabled -Drequire-system-font-provider=false
build libplacebo -Dvulkan=disabled -Dopengl=disabled -Dd3d11=disabled -Dglslang=disabled -Dshaderc=disabled -Dlcms=disabled \
  -Ddovi=disabled -Dlibdovi=disabled -Dunwind=disabled -Dxxhash=disabled -Ddemos=false -Dtests=false

(cd ffmpeg
  ./configure --prefix="$work/prefix" "${ffcross[@]}" --enable-pic --disable-autodetect --disable-everything --disable-network --disable-programs \
    --disable-doc --disable-avdevice --disable-debug --enable-zlib --enable-libdav1d --enable-protocol=file \
    --enable-demuxer=mov,matroska,avi,ogg,mpegps,mpegts,mpegvideo,m4v,h264,hevc \
    --enable-decoder=h264,hevc,vp8,vp9,libdav1d,mpeg1video,mpeg2video,mpeg4,msmpeg4v2,msmpeg4v3,h263,theora,mjpeg,prores,rawvideo,png \
    --enable-decoder=aac,aac_latm,mp1,mp2,mp3,ac3,eac3,opus,vorbis,flac,alac,pcm_* \
    --enable-parser=h264,hevc,vp8,vp9,av1,mpegvideo,mpeg4video,h263,mjpeg,png,aac,aac_latm,mpegaudio,ac3,opus,vorbis,flac \
    --enable-filter=aresample,aformat,format,scale,null,anull,rotate,transpose,hflip,vflip
  make -j"$(nproc)" install)

if [[ $target == windows ]]; then
  options=(--prefer-static -Dwasapi=enabled -Dwin32-threads=enabled "-Dc_link_args=-static -lstdc++") built=libmpv-2.dll
else
  options=(-Dpulse=enabled "-Dc_link_args=-Wl,--exclude-libs,ALL -Wl,-z,defs -lstdc++") built=libmpv.so.2
fi
meson setup mpv/build mpv "${cross[@]}" --prefix="$work/mpv-out" --libdir=lib --buildtype=release --auto-features=disabled -Dgpl=false -Dcplayer=false \
  -Dbuild-date=false -Dgl=disabled -Dzlib=enabled -Dstrip=true "${options[@]}"
ninja -C mpv/build install

rm -rf "$out"; mkdir -p "$out/licenses"
cp -L "$(find "$work/mpv-out" -name $built)" "$out/"
cp mpv/LICENSE.LGPL "$out/licenses/mpv-LGPL-2.1.txt"; cp ffmpeg/COPYING.LGPLv2.1 "$out/licenses/ffmpeg-LGPL-2.1.txt"
cp libplacebo/LICENSE "$out/licenses/libplacebo-LGPL-2.1.txt"; cp libass/COPYING "$out/licenses/libass.txt"; cp dav1d/COPYING "$out/licenses/dav1d.txt"
if [[ $target == windows ]]; then
  cp fribidi/COPYING "$out/licenses/fribidi-LGPL-2.1.txt"; cp harfbuzz/COPYING "$out/licenses/harfbuzz.txt"
  cp freetype/docs/FTL.TXT "$out/licenses/freetype.txt"; cp zlib/LICENSE "$out/licenses/zlib.txt"
fi
echo "$stamp" > "$out/stamp"
