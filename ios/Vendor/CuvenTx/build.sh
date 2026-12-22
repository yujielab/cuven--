#!/usr/bin/env bash
# 本机音频转码的库 CuvenTx：audio-tx/tx.c（从仓库里原来的地方拿来编，不另存一份）+ 精简的 FFmpeg 6.1.1，并成一个静态库。
# 云端用的是同一份 tx.c 编成的 WASM（audio-tx/build.sh）。解码器的名单两边要一样，tests/remux-audio.mjs 会对。
#
#   macOS（要 Xcode）→ build/CuvenTx.xcframework。生成工程时带上 CUVENTX=YES 才会链接，见 ios/project.yml 开头
#   Linux            → build/linux/libCuvenTx.a，只给 tests/remux-audio.mjs 用
#
# 编过一次就不再编（build/stamp 记着用什么编的）。出错时打出原因、退出码不是 0，不会留下半成品。
# macOS 自带的 bash 是 3.2：别用关联数组、${x,,}，空数组在 set -u 下展开也会报错；变量后面紧跟着中文时要写 ${x}，
# 不然中文的头一个字节会被当成变量名的一部分。
#
# 可以不设的环境变量：
#   CUVENTX_OUT     产物放哪儿（默认这个目录下的 build/）
#   CUVENTX_SLICES  macOS 上编哪几份（默认「iphoneos iphonesimulator」；CI 只要真机的；macosx 是给 tests/external.mjs 用的）
#   CUVENTX_FLAGS   另外加给 configure 的参数；CUVENTX_CFLAGS 另外加给编译器的（FFmpeg 和 tx.c 都加）
#   CUVENTX_CROSS   Linux 上交叉编译的前缀（aarch64-linux-gnu-：拿 qemu 跑 NEON 那条路）；CC 换编译器
#   FFMPEG_TARBALL  手上已有的源码包，就不下载了（照样对 SHA-256）
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TX="$(cd "$HERE/../../../audio-tx" && pwd)/tx.c"
INC="$HERE/include"
OUT="${CUVENTX_OUT:-$HERE/build}"
SLICES="${CUVENTX_SLICES:-iphoneos iphonesimulator}"
IOS_MIN=26.0

# SHA-256 在 2026-12-22 对过三处：ffmpeg.org（签名也验过）、Ubuntu 24.04 的源码包、BLFS 的镜像，三份一样
FF=ffmpeg-6.1.1
FF_SHA=8684f4b00f94b85461884c3719382f1261f0d9eb3d59640a1f4ac0873616f968
FF_URLS="https://ffmpeg.org/releases/$FF.tar.xz
https://mirrors.edge.kernel.org/ubuntu/pool/universe/f/ffmpeg/ffmpeg_6.1.1.orig.tar.xz
https://ftp.osuosl.org/pub/blfs/conglomeration/ffmpeg/$FF.tar.xz"

# 名单和 audio-tx/build.sh 一样。不同的是：汇编照开（手机上走 NEON）；pthreads 要开着——不是为了多线程解码，
# 是解码器的公共表靠它保证只填一次，两段声音同时转才不会撞上；iconv 单独关（--disable-autodetect 管不到 libc 里的）
FF_FLAGS="--enable-pic --enable-static --disable-shared --enable-pthreads
  --disable-programs --disable-doc --disable-debug --disable-everything --disable-network --disable-autodetect --disable-iconv
  --disable-avdevice --disable-avformat --disable-swscale --disable-postproc --disable-avfilter
  --enable-avcodec --enable-avutil --enable-swresample
  --enable-decoder=dca,truehd,mlp,opus,vorbis,pcm_s16le,pcm_s24le,pcm_s32le,pcm_f32le,pcm_s16be,pcm_s24be,pcm_u8,mp2,mp2float,mp3,mp3float
  --enable-encoder=ac3"

die() { echo "✗ $*" >&2; exit 1; }
sha() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi | cut -d' ' -f1; }

case "$(uname -s)" in
  Darwin) HOST=apple; PRODUCT=CuvenTx.xcframework; JOBS="$(sysctl -n hw.ncpu)" ;;
  Linux)  HOST=linux; PRODUCT=linux; JOBS="$(nproc)"; SLICES=linux ;;
  *) die "只会在 macOS 和 Linux 上编" ;;
esac

KEY="$(cat "$HERE/build.sh" "$TX" "$INC"/CuvenTx/* | sha) $SLICES ${CUVENTX_FLAGS:-} ${CUVENTX_CFLAGS:-} ${CUVENTX_CROSS:-} ${CC:-}"
if [ -e "$OUT/$PRODUCT" ] && [ "$(cat "$OUT/stamp" 2>/dev/null)" = "$KEY" ]; then
  echo "✓ 已经编好：$OUT/$PRODUCT"
  exit 0
fi

# FFmpeg 的 configure 不认带空格的路径：在临时目录里编，编完再搬
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cuventx.XXXXXX")"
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
  # shellcheck disable=SC2086  # 这两串参数就是要按空格拆开
  step "$(basename "$dir")：configure" "$WORK/$FF/configure" $FF_FLAGS "$@" ${CUVENTX_FLAGS:-}
  step "$(basename "$dir")：FFmpeg" make -j"$JOBS" libavcodec/libavcodec.a libswresample/libswresample.a libavutil/libavutil.a
}

LIBS="libavcodec/libavcodec.a libswresample/libswresample.a libavutil/libavutil.a"
TX_FLAGS="-O3 -std=c11 -fPIC -fvisibility=hidden ${CUVENTX_CFLAGS:-}"
NAMES="$(grep -oE 'tx_[a-z_]+\(' "$INC/CuvenTx/CuvenTx.h" | tr -d '(')"

# 从 nm 的输出里挑出露在外面、又不是 tx_* 的名字（两条下划线开头的是编译器塞的，像 ASan）。
# 一个都不该有：App 里要是再进来一个带 FFmpeg 的库，同名的函数会串
leaked() { awk 'NF == 3 { print $3 }' | sed 's/^_//' | grep -vE '^(tx_|__)' || true; }

# 编两个用到它的小程序：少了哪个函数、Swift 认不出这个模块，在这里就露馅。带着毛病的库交出去，整个 App 都编不过
cat > "$WORK/try.c" <<'EOF'
#include "CuvenTx/CuvenTx.h"
int main(void) { TX *t = tx_open(1, 48000, 6, 24, 0, 0, 6, 640000); tx_close(t); return t ? 0 : 1; }
EOF
cat > "$WORK/try.swift" <<'EOF'
import CuvenTx
func probe() -> Bool { guard let t = tx_open(1, 48000, 6, 24, nil, 0, 6, 640_000) else { return false }; tx_close(t); return true }
EOF

# 编译器和它的参数…：并成一个 .o，不在名单里的名字就地变成内部的（光靠 -fvisibility=hidden 不行，静态库里照样看得见）。
# 有的链接器并 .o 时不认名单，那就先并起来，名字交给 nmedit
merge() {
  # shellcheck disable=SC2086
  "$@" -nostdlib -r -Wl,-exported_symbols_list,names -o CuvenTx.o tx.o $LIBS || "$@" -nostdlib -r -o CuvenTx.o tx.o $LIBS
}

# apple 平台 目标 → $WORK/<平台>/libCuvenTx.a
apple() {
  local sdk="$1" target="$2" dir="$WORK/$1" cc root flags
  cc="$(xcrun --sdk "$sdk" --find clang)"
  root="$(xcrun --sdk "$sdk" --show-sdk-path)"
  flags="-target $target -isysroot $root"
  ffmpeg "$dir" --enable-cross-compile --target-os=darwin --arch=arm64 --cc="$cc" \
    --ar="$(xcrun --sdk "$sdk" --find ar)" --ranlib="$(xcrun --sdk "$sdk" --find ranlib)" --nm="$(xcrun --sdk "$sdk" --find nm)" \
    --extra-cflags="$flags ${CUVENTX_CFLAGS:-}" --extra-ldflags="$flags"
  # shellcheck disable=SC2086
  step "${sdk}：tx.c" "$cc" $flags $TX_FLAGS -I"$WORK/$FF" -I"$dir" -include "$INC/CuvenTx/CuvenTx.h" -c "$TX" -o tx.o
  # shellcheck disable=SC2086
  printf '_%s\n' $NAMES > names
  # shellcheck disable=SC2086
  step "${sdk}：合并" merge "$cc" $flags
  if [ -n "$(xcrun --sdk "$sdk" nm -gU CuvenTx.o | leaked)" ]; then
    echo "· ${sdk}：nmedit"
    xcrun --sdk "$sdk" nmedit -s names CuvenTx.o || true
    # 藏不住也照用：App 里眼下只有这一份 FFmpeg，不会撞名；为这个整个不要就亏了
    [ -z "$(xcrun --sdk "$sdk" nm -gU CuvenTx.o | leaked)" ] || echo "! ${sdk}：FFmpeg 的名字还露在外面，以后别再往 App 里加带 FFmpeg 的库"
  fi
  step "${sdk}：静态库" xcrun --sdk "$sdk" libtool -static -o libCuvenTx.a CuvenTx.o
  # shellcheck disable=SC2086
  step "${sdk}：试着链接" "$cc" $flags -I"$INC" -o try "$WORK/try.c" libCuvenTx.a
  step "${sdk}：Swift 认得出来" xcrun --sdk "$sdk" swiftc -target "$target" -sdk "$root" -I "$INC" -typecheck "$WORK/try.swift"
}

linux() {
  local dir="$WORK/linux" x="${CUVENTX_CROSS:-}" cc
  cc="${CC:-${x}gcc}"
  set -- --cc="$cc" --extra-cflags="${CUVENTX_CFLAGS:-}" --extra-ldflags="${CUVENTX_CFLAGS:-}"
  if [ -n "$x" ]; then set -- "$@" --enable-cross-compile --cross-prefix="$x" --target-os=linux --arch="${x%%-*}"
  elif ! command -v nasm >/dev/null; then set -- "$@" --disable-x86asm; fi
  ffmpeg "$dir" "$@"
  # shellcheck disable=SC2086
  step "linux：tx.c" "$cc" $TX_FLAGS -I"$WORK/$FF" -I"$dir" -include "$INC/CuvenTx/CuvenTx.h" -c "$TX" -o tx.o
  # shellcheck disable=SC2086
  step "linux：合并" "${x}ld" -r -o CuvenTx.o tx.o $LIBS
  step "linux：藏起别的名字" "${x}objcopy" --wildcard --keep-global-symbol='tx_*' CuvenTx.o
  [ -z "$("${x}nm" -g --defined-only CuvenTx.o | leaked)" ] || die "linux：FFmpeg 的名字还露在外面"
  step "linux：静态库" "${x}ar" rcs libCuvenTx.a CuvenTx.o
  # shellcheck disable=SC2086
  step "linux：试着链接" "$cc" ${CUVENTX_CFLAGS:-} -I"$INC" -o try "$WORK/try.c" libCuvenTx.a -lm -lpthread
}

fetch
step "解开源码" tar -C "$WORK" -xf "$WORK/src.tar.xz"
if [ "$HOST" = linux ]; then
  linux
  mkdir -p "$WORK/out/linux"
  cp libCuvenTx.a "$WORK/out/linux/"
else
  set --
  for s in $SLICES; do
    case "$s" in
      iphoneos) apple "$s" "arm64-apple-ios$IOS_MIN" ;;
      iphonesimulator) apple "$s" "arm64-apple-ios$IOS_MIN-simulator" ;;
      macosx) apple "$s" "arm64-apple-macos$IOS_MIN" ;;
      *) die "不认识的平台：$s" ;;
    esac
    set -- "$@" -library "$WORK/$s/libCuvenTx.a" -headers "$INC"
  done
  step "xcframework" xcodebuild -create-xcframework "$@" -output "$WORK/out/CuvenTx.xcframework"
fi

# 全都好了才换掉旧的
mkdir -p "$OUT"
rm -rf "${OUT:?}/$PRODUCT" "$OUT/stamp"
mv "$WORK/out/$PRODUCT" "$OUT/$PRODUCT"
cp "$WORK/$FF/COPYING.LGPLv2.1" "$OUT/"
echo "$KEY" > "$OUT/stamp"
echo "✓ $OUT/$PRODUCT"
OK=1
