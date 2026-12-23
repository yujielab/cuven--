#!/bin/bash
# 兄弟会话开工前跑一次（临时的，合并前删掉）：装 Swift、ffmpeg、mkvtoolnix、jq，要的话起几台测试用的 Emby / Jellyfin
#   bash tools/emby-briefs/setup.sh [emby] [emby48] [emby47] [jellyfin] [jellyfin108]
# 然后每条命令前 . /tmp/cuven-tools/env.sh
set -u
cd "$(dirname "$0")/../.." || exit 1
T=/tmp/cuven-tools; V=swift-6.4.4-RELEASE; W=/tmp/cuven-servers; mkdir -p $T/part $W
need=(); for c in ffmpeg:ffmpeg mkvmerge:mkvtoolnix jq:jq; do command -v "${c%%:*}" >/dev/null || need+=("${c##*:}"); done
[ ${#need[@]} = 0 ] || (apt-get update -qq; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${need[@]}") >/tmp/cuven-tools/apt.log 2>&1 &
if [ ! -x $T/$V-ubuntu24.04/usr/bin/swiftc ]; then
  curl -fsSL --retry 5 --retry-all-errors -C - -o $T/swift.tgz "https://download.swift.org/swift-6.4.4-release/ubuntu2404/$V/$V-ubuntu24.04.tar.gz" &&
    tar xzf $T/swift.tgz -C $T/part && mv $T/part/$V-ubuntu24.04 $T/ && rm -f $T/swift.tgz || { echo "Swift 没下成，再跑一次会接着下"; exit 1; }
fi
echo "export SWIFTC=$T/$V-ubuntu24.04/usr/bin/swiftc LD_LIBRARY_PATH=$T/$V-ubuntu24.04/usr/lib/swift/linux" > $T/env.sh
wait; . $T/env.sh; "$SWIFTC" --version 2>&1 | head -1; ffmpeg -version | head -1
[ $# = 0 ] && exit 0
if ! docker info >/dev/null 2>&1; then
  nohup dockerd --iptables=false --bridge=none --storage-driver=overlay2 --data-root $W/docker > $W/dockerd.log 2>&1 &
  for _ in $(seq 40); do docker info >/dev/null 2>&1 && break; sleep 0.5; done
fi
bash tests/emby/make-library.sh $W/library >/dev/null
for s in "$@"; do
  case $s in
    emby)        NAME=cuven-emby IMAGE=emby/embyserver:latest        bash tests/emby/start-emby.sh $W 18097 ;;
    emby48)      NAME=cuven-emby48 IMAGE=emby/embyserver:4.8.11.0    bash tests/emby/start-emby.sh $W 18098 ;;
    emby47)      NAME=cuven-emby47 IMAGE=emby/embyserver:4.7.14.0    bash tests/emby/start-emby.sh $W 18099 ;;
    jellyfin)    NAME=cuven-jf IMAGE=jellyfin/jellyfin:latest        bash tests/emby/start-jellyfin.sh $W 18096 ;;
    jellyfin108) NAME=cuven-jf108 IMAGE=jellyfin/jellyfin:10.8.13    bash tests/emby/start-jellyfin.sh $W 18095 ;;
    *) echo "不认得 $s" ;;
  esac > "$W/$s.log" 2>&1 && echo "$s 起好了，环境变量在 $W/$s.log 末尾" || echo "$s 没起来，看 $W/$s.log"
done
