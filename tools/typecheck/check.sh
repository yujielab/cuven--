#!/bin/bash
# 在 Linux 上把 App 的片库、外接服务器、下载、云端同步那部分真的编一遍。推送之前先过这个：半分钟；CI 的 Mac 上编一次要十多分钟。
#   bash tools/typecheck/check.sh
# 苹果的框架用 src/ 里的替身顶着。界面（SwiftUI 那些）、播放器这里编不了，只查写法，编不编得过看 CI。
#   SWIFTC=<swiftc>  不写就找 PATH 里的，再没有就把 Swift 下到 $TOOLS（默认 /tmp/cuven-tools；压缩包 1.1 GB，解开 3.5 GB）
#   OUT=<目录>       中间结果放哪儿（默认 /tmp/cuven-typecheck），第二次起快一些
#   MAIN=state       换成 src/state.swift 那一套（观看状态和服务器互通），编的时候另给一个 OUT；MAIN=live 是 src/live.swift（tests/live.mjs），MAIN=offline 是没有网时的那一套（tests/offline.mjs）
# 编出来的 $OUT/app 能连着真的 Emby / Jellyfin 把「登录 → 取最新的 → 搜 → 点开剧」走一遍：用法见 src/main.swift
set -u
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../.." && pwd); OUT=${OUT:-/tmp/cuven-typecheck}; TOOLS=${TOOLS:-/tmp/cuven-tools}
V=swift-6.4.4-RELEASE; SW=${SWIFTC:-$(command -v swiftc || true)}
if [ -z "$SW" ]; then
  SW=$TOOLS/$V-ubuntu24.04/usr/bin/swiftc
  if [ ! -x "$SW" ]; then
    # 半路断了的接着下；解在一边，全了才挪过去，不会留下半份
    echo "下 Swift（$V）……"; mkdir -p "$TOOLS/part"
    curl -fsSL --retry 5 --retry-all-errors -C - -o "$TOOLS/swift.tgz" "https://download.swift.org/swift-6.4.4-release/ubuntu2404/$V/$V-ubuntu24.04.tar.gz" &&
      tar xzf "$TOOLS/swift.tgz" -C "$TOOLS/part" && mv "$TOOLS/part/$V-ubuntu24.04" "$TOOLS/" && rm -f "$TOOLS/swift.tgz" || { echo "没下成，再跑一次会接着下"; exit 1; }
  fi
fi
echo "SWIFTC=$SW"
mkdir -p "$OUT"/{mods,lib,src}
one() { "$SW" -swift-version 5 -parse-as-library -emit-library -static -emit-module -module-name "$1" -emit-module-path "$OUT/mods/$1.swiftmodule" -o "$OUT/lib/lib$1.a" "$HERE/src/$1.swift" -I "$OUT/mods" -module-cache-path "$OUT/mc" 2>&1 | grep -E "error" | head; }
if [ ! -f "$OUT/lib/libSwiftUI.a" ] || [ -n "$(find "$HERE/src" -newer "$OUT/lib/libSwiftUI.a" -name '*.swift' ! -name app.swift ! -name main.swift ! -name login.swift ! -name browse.swift ! -name plex.swift ! -name follow.swift ! -name pool.swift ! -name state.swift ! -name live.swift ! -name offline.swift ! -name folder.swift)" ]; then
  for m in Security os Network UIKit; do one $m; done
  for m in CryptoKit AVFoundation BackgroundTasks UserNotifications VideoToolbox SwiftUI; do one $m; done
fi
cd "$ROOT" || exit 1; E=ios/Cuven/External; C=ios/Cuven/Core
# Linux 的 Foundation 里没有的几样去掉；测试用的程序不连正式的后端（STREAM=<地址>：连测试里假的那一台）；NEWEST：只记最新的几部，要找的那部多半不在里面，和大的服务器上一样
sed "s/URLSessionConfiguration.background(withIdentifier: [^)]*)/URLSessionConfiguration.default/" $C/Precache.swift > "$OUT/src/Precache.swift"
sed -e 's#static let base = Backend.streamBase#static let base = ProcessInfo.processInfo.environment["STREAM"] ?? "http://127.0.0.1:9"#' -e '/cfg.waitsForConnectivity/d' -e 's/cfg.urlCache = .*/cfg.urlCache = nil/' $C/API.swift > "$OUT/src/API.swift"
grep -q '127.0.0.1:9' "$OUT/src/API.swift" || { echo "API.swift 里后端地址的写法变了：改 check.sh 的 sed"; exit 1; }
sed 's/static let newest = 40/static var newest: Int { Int(ProcessInfo.processInfo.environment["NEWEST"] ?? "") ?? 40 }/' $E/ExternalBrowse.swift > "$OUT/src/ExternalBrowse.swift"
sleep 1        # 刚写好就编，机器忙时编译器会说「编的时候文件变了」
"$SW" -swift-version 5 -parse-as-library -Onone -j4 -module-name Cuven -o "$OUT/app" -I "$OUT/mods" -L "$OUT/lib" -module-cache-path "$OUT/mc" -Xfrontend -import-module -Xfrontend FoundationNetworking -Xfrontend -import-module -Xfrontend Observation \
  $(ls $E/*.swift | grep -v ExternalBrowse.swift) "$OUT/src/ExternalBrowse.swift" $E/Remux/*.swift $E/Engine/*.swift \
  $C/{Stores,LibrarySearch,TitleText,Models,FileName,Requests,CloudSync,SavedSync,DeepLink,FilmYears,NewTitles,NewEpisodes,LibraryReport,LibraryOrder,LibraryMemory,TrackPrefs,RequestBatch,Obfuscation,TrackMemory,TrackWatch,DeviceLink,OfflineArt,OfflineKit,SpotlightIndex,SpotlightTitles,LibraryMark}.swift ios/Shared/L10n.swift \
  "$HERE"/src/app.swift "$HERE/src/${MAIN:-main}.swift" $([ "${MAIN:-main}" = main ] && echo "$HERE/src/login.swift" "$HERE/src/browse.swift" "$HERE/src/pool.swift" "$HERE/src/plex.swift" "$HERE/src/follow.swift") "$OUT"/src/{Precache,API}.swift -lSwiftUI -lUIKit -lAVFoundation -lBackgroundTasks -lCryptoKit -lNetwork -lSecurity -lUserNotifications -lVideoToolbox -los > "$OUT/out.txt" 2>&1 &
"$SW" -frontend -parse $(find ios/Cuven ios/Shared -name '*.swift') > "$OUT/parse.txt" 2>&1; p=$?
wait $!; e=$?
grep -hE "^[^ ].* error:" "$OUT/out.txt" "$OUT/parse.txt" | sort -u | head -40
echo "编译 $([ $e = 0 ] && echo 通过 || echo "不过，全文在 $OUT/out.txt")，写法 $([ $p = 0 ] && echo 通过 || echo "不过，全文在 $OUT/parse.txt")"
[ $e = 0 ] && [ $p = 0 ]
