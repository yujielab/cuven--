#!/usr/bin/env bash
# 手机上放 TS、AVI、WMV、RMVB… 用的库 CuvenVx：vx.c + 精简的 FFmpeg 7.1.6，并成一个静态库。
# 和 CuvenTx（音频转码）各是各的：那边的 FFmpeg 要和云端的 WASM 一个版本；这边读的是用户服务器上随便什么文件，要跟着安全更新走。
#
#   macOS（要 Xcode）→ build/CuvenVx.xcframework。生成工程时带上 CUVENVX=YES 才会链接，见 ios/project.yml 开头
#   Linux            → build/linux/libCuvenVx.a，只给 tests/external.mjs 用
#
# 编过一次就不再编（build/stamp 记着用什么编的）。出错时打出原因、退出码不是 0，不会留下半成品。
# macOS 自带的 bash 是 3.2：别用关联数组、${x,,}，空数组在 set -u 下展开也会报错；变量后面紧跟着中文时要写 ${x}，
# 不然中文的头一个字节会被当成变量名的一部分。
#
# 可以不设的环境变量：
#   CUVENVX_OUT     产物放哪儿（默认这个目录下的 build/）
#   CUVENVX_SLICES  macOS 上编哪几份（默认「iphoneos iphonesimulator」；CI 只要真机的；macosx 是给 tests/external.mjs 用的）
#   CUVENVX_FLAGS   另外加给 configure 的参数；CUVENVX_CFLAGS 另外加给编译器的（FFmpeg 和 vx.c 都加）
#   FFMPEG_TARBALL  手上已有的源码包，就不下载了（照样对 SHA-256）
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/vx.c"
INC="$HERE/include"
OUT="${CUVENVX_OUT:-$HERE/build}"
SLICES="${CUVENVX_SLICES:-iphoneos iphonesimulator}"
IOS_MIN=26.0

# SHA-256 在 2026-12-23 对过两处：ffmpeg.org（签名也验过）、Debian 的源码包，两份一样
FF=ffmpeg-7.1.6
FF_SHA=d1406dea139dba8b99409d78222272fe25fe30cc5dad7e11c70874f45e4ed17f
FF_URLS="https://ffmpeg.org/releases/$FF.tar.xz
https://mirrors.edge.kernel.org/debian/pool/main/f/ffmpeg/ffmpeg_7.1.6.orig.tar.xz
https://deb.debian.org/debian/pool/main/f/ffmpeg/ffmpeg_7.1.6.orig.tar.xz"

# 只开用得着的，没列在这里的格式一律不认。GPL、nonfree 的都没开
DEMUXERS=mpegts,mpegps,mpegvideo,avi,asf,asf_o,rm,flv,live_flv,matroska,mov,ogg,wtv,dv,nsv,xmv
# TS 里没写明是什么的流，靠这几个去认
DEMUXERS=$DEMUXERS,aac,ac3,eac3,dts,truehd,mp3,loas,h264,hevc,m4v
VIDEO=mpeg1video,mpeg2video,mpeg4,msmpeg4v1,msmpeg4v2,msmpeg4v3,wmv1,wmv2,wmv3,vc1,wmv3image,vc1image,mss1,mss2,h261,h263,h263i,h263p,h264,hevc
VIDEO=$VIDEO,flv,vp3,theora,vp5,vp6,vp6a,vp6f,vp7,vp8,vp9,rv10,rv20,rv30,rv40,mjpeg,mjpegb,cinepak,indeo2,indeo3,indeo4,indeo5,svq1,svq3,dvvideo,msvideo1
AUDIO=mp1float,mp2float,mp3float,mp3adufloat,mp3on4float,aac,aac_latm,ac3,eac3,dca,truehd,mlp,flac,alac,vorbis,opus,speex,nellymoser,gsm_ms,amrnb,amrwb
AUDIO=$AUDIO,wmav1,wmav2,wmapro,wmalossless,wmavoice,cook,ra_144,ra_288,sipr,ralf,atrac3,atrac3p,imc,qdm2,qdmc,truespeech
AUDIO=$AUDIO,adpcm_ms,adpcm_ima_wav,adpcm_ima_qt,adpcm_swf,adpcm_yamaha
AUDIO=$AUDIO,pcm_u8,pcm_s8,pcm_s16le,pcm_s16be,pcm_s24le,pcm_s24be,pcm_s32le,pcm_s32be,pcm_f32le,pcm_f32be,pcm_f64le,pcm_alaw,pcm_mulaw,pcm_bluray,pcm_dvd
CAPTIONS=pgssub,dvdsub,dvbsub,xsub
PARSERS=dvdsub,dvbsub,aac,aac_latm,ac3,amr,cook,dca,dvaudio,flac,h261,h263,h264,hevc,mjpeg,mlp,mpeg4video,mpegaudio,mpegvideo,opus,rv34,sipr,vc1,vorbis,vp3,vp8,vp9

# 汇编照开（手机上走 NEON）；pthreads 要开着：解画面时几个核一起上
FF_FLAGS="--enable-pic --enable-static --disable-shared --enable-pthreads
  --disable-programs --disable-doc --disable-debug --disable-everything --disable-network --disable-autodetect --disable-iconv --disable-avdevice
  --enable-avformat --enable-avcodec --enable-avfilter --enable-swscale --enable-swresample --enable-avutil
  --enable-demuxer=$DEMUXERS --enable-decoder=$VIDEO,$AUDIO,$CAPTIONS --enable-parser=$PARSERS
  --enable-bsf=extract_extradata,vp9_superframe_split --enable-filter=bwdif,scale,format"
# 谁用到谁的排在前面
LIBS="libavfilter/libavfilter.a libavformat/libavformat.a libavcodec/libavcodec.a libswscale/libswscale.a libswresample/libswresample.a libavutil/libavutil.a"

die() { echo "✗ $*" >&2; exit 1; }
sha() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi | cut -d' ' -f1; }

case "$(uname -s)" in
  Darwin) HOST=apple; PRODUCT=CuvenVx.xcframework; JOBS="$(sysctl -n hw.ncpu)" ;;
  Linux)  HOST=linux; PRODUCT=linux; JOBS="$(nproc)"; SLICES=linux ;;
  *) die "只会在 macOS 和 Linux 上编" ;;
esac

KEY="$(cat "$HERE/build.sh" "$SRC" "$INC"/CuvenVx/* | sha) $SLICES ${CUVENVX_FLAGS:-} ${CUVENVX_CFLAGS:-} ${CC:-}"
if [ -e "$OUT/$PRODUCT" ] && [ "$(cat "$OUT/stamp" 2>/dev/null)" = "$KEY" ]; then
  echo "✓ 已经编好：$OUT/$PRODUCT"
  exit 0
fi

# FFmpeg 的 configure 不认带空格的路径：在临时目录里编，编完再搬
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cuvenvx.XXXXXX")"
# 变量没设、命令没找到这些错，老 bash 走到 EXIT 时退出码会变成 0：没走到最后一行的一律算失败
OK=
trap 'rm -rf "$WORK"; [ -n "$OK" ] || exit 1' EXIT
LOG="$WORK/log"

# step 名字 命令…：输出先收着，出错了才打
step() {
  local name="$1"; shift
  echo "· $name"
  "$@" >"$LOG" 2>&1 && return 0
  # make 是几个一起编的，报错的那几行不一定在最后
  echo "── 报错的行："; grep -nE 'error|undefined|not found' "$LOG" | head -20 || true
  echo "── 最后 60 行："; tail -n 60 "$LOG"
  case "$name" in *configure) echo "── config.log："; tail -n 40 ffbuild/config.log || true ;; esac
  die "$name 失败"
}

fetch() {
  local url
  if [ -n "${FFMPEG_TARBALL:-}" ]; then cp "$FFMPEG_TARBALL" "$WORK/src.tar.xz"
  else
    for url in $FF_URLS; do
      echo "· 下载 $url"
      curl -fsSL --connect-timeout 15 --max-time 90 --retry 1 -o "$WORK/src.tar.xz" "$url" || continue
      [ "$(sha "$WORK/src.tar.xz")" = "$FF_SHA" ] && return 0
      echo "  SHA-256 对不上，换下一个地方"
    done
    die "FFmpeg 的源码没下到"
  fi
  [ "$(sha "$WORK/src.tar.xz")" = "$FF_SHA" ] || die "FFmpeg 源码包的 SHA-256 对不上：$FFMPEG_TARBALL"
}

# ffmpeg 目录 configure 的参数…：在自己的目录里编，同一份源码能编好几份
ffmpeg() {
  local dir="$1"; shift
  mkdir -p "$dir"; cd "$dir"
  # shellcheck disable=SC2086  # 这几串参数就是要按空格拆开
  step "$(basename "$dir")：configure" "$WORK/$FF/configure" $FF_FLAGS "$@" ${CUVENVX_FLAGS:-}
  # shellcheck disable=SC2086
  step "$(basename "$dir")：FFmpeg" make -j"$JOBS" $LIBS
}

# 不能加 -fvisibility=hidden：苹果的 ld -r 会把藏着的 vx_* 也变成内部的。露哪些名字由下面的名单管
VX_FLAGS="-O2 -std=c11 -fPIC ${CUVENVX_CFLAGS:-}"
NAMES="$(grep -oE 'vx_[a-z_]+\(' "$INC/CuvenVx/CuvenVx.h" | tr -d '(')"

# 从 nm 的输出里挑出露在外面、又不是 vx_* 的名字（两条下划线开头的是编译器塞的，像 ASan）。
# 一个都不该有：App 里还有一份 FFmpeg（CuvenTx），版本不一样，同名的函数串了会崩
leaked() { awk 'NF == 3 { print $3 }' | sed 's/^_//' | grep -vE '^(vx_|__)' || true; }

# 编两个用到它的小程序：少了哪个函数、Swift 认不出这个模块，在这里就露馅。带着毛病的库交出去，整个 App 都编不过
cat > "$WORK/try.c" <<'EOF'
#include "CuvenVx/CuvenVx.h"
int main(void) { VXSource s = {0}; int e = 0; VX *v = vx_open(&s, "", 0, &e); VXVideo *d = v ? vx_video_open(v, 0, 8, 1, 0) : 0; return d ? 1 : 0; }
EOF
cat > "$WORK/try.swift" <<'EOF'
import CuvenVx
func probe() -> Bool { var s = VXSource(); var e: Int32 = 0; guard let v = vx_open(&s, "", 0, &e) else { return false }; vx_close(v); return true }
EOF

# 编译器和它的参数…：并成一个 .o，不在名单里的名字就地变成内部的（光靠 -fvisibility=hidden 不行，静态库里照样看得见）。
# 有的链接器并 .o 时不认名单，那就先并起来，名字交给 nmedit
merge() {
  # shellcheck disable=SC2086
  "$@" -nostdlib -r -Wl,-exported_symbols_list,names -o CuvenVx.o vx.o $LIBS || "$@" -nostdlib -r -o CuvenVx.o vx.o $LIBS
}

# apple 平台 目标 → $WORK/<平台>/libCuvenVx.a
apple() {
  local sdk="$1" target="$2" dir="$WORK/$1" cc root flags
  cc="$(xcrun --sdk "$sdk" --find clang)"
  root="$(xcrun --sdk "$sdk" --show-sdk-path)"
  flags="-target $target -isysroot $root"
  ffmpeg "$dir" --enable-cross-compile --target-os=darwin --arch=arm64 --cc="$cc" \
    --ar="$(xcrun --sdk "$sdk" --find ar)" --ranlib="$(xcrun --sdk "$sdk" --find ranlib)" --nm="$(xcrun --sdk "$sdk" --find nm)" \
    --extra-cflags="$flags ${CUVENVX_CFLAGS:-}" --extra-ldflags="$flags"
  # shellcheck disable=SC2086
  step "${sdk}：vx.c" "$cc" $flags $VX_FLAGS -I"$WORK/$FF" -I"$dir" -include "$INC/CuvenVx/CuvenVx.h" -c "$SRC" -o vx.o
  # shellcheck disable=SC2086
  printf '_%s\n' $NAMES > names
  # shellcheck disable=SC2086
  step "${sdk}：合并" merge "$cc" $flags
  if [ -n "$(xcrun --sdk "$sdk" nm -gU CuvenVx.o | leaked)" ]; then
    echo "· ${sdk}：nmedit"
    xcrun --sdk "$sdk" nmedit -s names CuvenVx.o || true
    # 藏不住的不能用：和 CuvenTx 里的那份会撞名
    [ -z "$(xcrun --sdk "$sdk" nm -gU CuvenVx.o | leaked)" ] || die "${sdk}：FFmpeg 的名字还露在外面"
  fi
  step "${sdk}：静态库" xcrun --sdk "$sdk" libtool -static -o libCuvenVx.a CuvenVx.o
  # shellcheck disable=SC2086
  step "${sdk}：试着链接" "$cc" $flags -I"$INC" -o try "$WORK/try.c" libCuvenVx.a
  step "${sdk}：Swift 认得出来" xcrun --sdk "$sdk" swiftc -target "$target" -sdk "$root" -I "$INC" -typecheck "$WORK/try.swift"
}

linux() {
  local dir="$WORK/linux" cc="${CC:-gcc}"
  set -- --cc="$cc" --extra-cflags="${CUVENVX_CFLAGS:-}" --extra-ldflags="${CUVENVX_CFLAGS:-}"
  command -v nasm >/dev/null || set -- "$@" --disable-x86asm
  ffmpeg "$dir" "$@"
  # shellcheck disable=SC2086
  step "linux：vx.c" "$cc" $VX_FLAGS -Wall -I"$WORK/$FF" -I"$dir" -include "$INC/CuvenVx/CuvenVx.h" -c "$SRC" -o vx.o
  # shellcheck disable=SC2086
  step "linux：合并" ld -r -o CuvenVx.o vx.o $LIBS
  step "linux：藏起别的名字" objcopy --wildcard --keep-global-symbol='vx_*' CuvenVx.o
  [ -z "$(nm -g --defined-only CuvenVx.o | leaked)" ] || die "linux：FFmpeg 的名字还露在外面"
  step "linux：静态库" ar rcs libCuvenVx.a CuvenVx.o
  # shellcheck disable=SC2086
  step "linux：试着链接" "$cc" ${CUVENVX_CFLAGS:-} -I"$INC" -o try "$WORK/try.c" libCuvenVx.a -lm -lpthread
}

fetch
step "解开源码" tar -C "$WORK" -xf "$WORK/src.tar.xz"
if [ "$HOST" = linux ]; then
  linux
  mkdir -p "$WORK/out/linux"
  cp libCuvenVx.a "$WORK/out/linux/"
else
  set --
  for s in $SLICES; do
    case "$s" in
      iphoneos) apple "$s" "arm64-apple-ios$IOS_MIN" ;;
      iphonesimulator) apple "$s" "arm64-apple-ios$IOS_MIN-simulator" ;;
      macosx) apple "$s" "arm64-apple-macos$IOS_MIN" ;;
      *) die "不认识的平台：$s" ;;
    esac
    set -- "$@" -library "$WORK/$s/libCuvenVx.a" -headers "$INC"
  done
  step "xcframework" xcodebuild -create-xcframework "$@" -output "$WORK/out/CuvenVx.xcframework"
fi

# 全都好了才换掉旧的
mkdir -p "$OUT"
rm -rf "${OUT:?}/$PRODUCT" "$OUT/stamp"
mv "$WORK/out/$PRODUCT" "$OUT/$PRODUCT"
cp "$WORK/$FF/COPYING.LGPLv2.1" "$OUT/"
echo "$KEY" > "$OUT/stamp"
echo "✓ $OUT/$PRODUCT"
OK=1
