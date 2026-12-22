#!/usr/bin/env bash
# 起一台测试用的 Emby，走完向导、建库、建用户；已经有了就只把它再开起来。
# 口令是当场随机编的，放在数据目录的 accounts.env 里（不进仓库），最后打印出来。
# 用法：start-emby.sh <放哪儿> [端口，默认 18097]；镜像用 IMAGE 换
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="${1:?要一个目录}"
PORT="${2:-18097}"
NAME="${NAME:-cuven-test-emby}"
IMAGE="${IMAGE:-emby/embyserver:latest}"
DATA="$ROOT/$NAME"
BASE="http://127.0.0.1:$PORT"
[ -d "$ROOT/library/media" ] || "$HERE/make-library.sh" "$ROOT/library" >/dev/null
mkdir -p "$DATA/config/config"
ENVF="$DATA/accounts.env"
if [ ! -s "$ENVF" ]; then
  pw() { head -c 9 /dev/urandom | base64 | tr '+/' 'xy'; }
  printf 'ADMIN_USER=admin\nADMIN_PASS=%s\nVIEWER_USER=viewer\nVIEWER_PASS=%s\nDIRECT_USER=direct\nDIRECT_PASS=%s\n' "$(pw)" "$(pw)" "$(pw)" > "$ENVF"
fi
. "$ENVF"
if [ ! -s "$DATA/config/config/system.xml" ]; then
  cat > "$DATA/config/config/system.xml" <<X
<?xml version="1.0"?>
<ServerConfiguration xmlns:xsd="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
  <EnableUPnP>false</EnableUPnP>
  <PublicPort>$PORT</PublicPort>
  <PublicHttpsPort>$((PORT + 1000))</PublicHttpsPort>
  <HttpServerPortNumber>$PORT</HttpServerPortNumber>
  <HttpsPortNumber>$((PORT + 1000))</HttpsPortNumber>
  <EnableAutoUpdate>false</EnableAutoUpdate>
</ServerConfiguration>
X
  chmod -R a+rwX "$DATA/config"
fi
if [ -z "$(docker ps -q -f "name=^$NAME$")" ]; then
  docker rm "$NAME" >/dev/null 2>&1 || true
  docker run -d --name "$NAME" --network host -v "$DATA/config:/config" -v "$ROOT/library/media:/media:ro" "$IMAGE" >/dev/null
fi
API="$BASE/emby"
AUTH='Emby Client="cuven-test", Device="setup", DeviceId="cuven-setup", Version="1.0"'
j() { curl -sS --fail-with-body --noproxy '*' -m 60 -H "Content-Type: application/json" -H "X-Emby-Authorization: $AUTH" ${TOKEN:+-H "X-Emby-Token: $TOKEN"} "$@"; }
for i in $(seq 1 120); do
  j "$API/System/Info/Public" 2>/dev/null | grep -q '"Version"' && break
  sleep 1
done
# 向导走完以后这一条要登录才给看（401）
if j "$API/Startup/Configuration" >/dev/null 2>&1; then
  j -X POST "$API/Startup/Configuration" -d '{"UICulture":"zh-CN","MetadataCountryCode":"CN","PreferredMetadataLanguage":"zh"}' >/dev/null
  j "$API/Startup/User" >/dev/null
  j -X POST "$API/Startup/User" -d "{\"Name\":\"$ADMIN_USER\",\"Password\":\"$ADMIN_PASS\"}" >/dev/null
  j -X POST "$API/Startup/RemoteAccess" -d '{"EnableRemoteAccess":true,"EnableAutomaticPortMapping":false}' >/dev/null
  j -X POST "$API/Startup/Complete" >/dev/null
fi
login() { j -X POST "$API/Users/AuthenticateByName" -d "{\"Username\":\"$1\",\"Pw\":\"$2\"}"; }
TOKEN="$(login "$ADMIN_USER" "$ADMIN_PASS" | jq -r .AccessToken)"
if [ "$(j "$API/Library/VirtualFolders" | jq length)" = 0 ]; then
  # 不联网取资料：测的是接口，不是 TMDB
  lib() { # 名字 类型（混合的留空） 目录…
    jq -n --arg n "$1" --arg t "$2" '{Name:$n,CollectionType:$t,RefreshLibrary:false,Paths:$ARGS.positional,
      LibraryOptions:{EnableRealtimeMonitor:false,PathInfos:($ARGS.positional|map({Path:.})),SaveLocalMetadata:false,DownloadImagesInAdvance:false,EnableAutomaticSeriesGrouping:true,
      TypeOptions:[{Type:"Movie"},{Type:"Series"},{Type:"Season"},{Type:"Episode"}]|map(.+{MetadataFetchers:[],ImageFetchers:["Image Capture"]})}}' --args "${@:3}" \
      | j -X POST "$API/Library/VirtualFolders" -d @- >/dev/null
  }
  lib 电影 movies /media/movies
  lib 剧集 tvshows /media/shows /media/shows2
  lib 混合 "" /media/mixed
  lib 音乐 music /media/music
  j -X POST "$API/Library/Refresh" >/dev/null
fi
user() { # 名字 口令 策略里要改的几项（JSON）
  local id; id="$(j "$API/Users/Query" | jq -r --arg n "$1" '.Items[]|select(.Name==$n)|.Id')"
  [ -n "$id" ] && return
  id="$(j -X POST "$API/Users/New" -d "{\"Name\":\"$1\"}" | jq -r .Id)"
  j -X POST "$API/Users/$id/Password" -d "{\"Id\":\"$id\",\"CurrentPw\":\"\",\"NewPw\":\"$2\",\"ResetPassword\":false}" >/dev/null
  j "$API/Users/$id" | jq --argjson p "$3" '.Policy + $p' | j -X POST "$API/Users/$id/Policy" -d @- >/dev/null
}
user "$VIEWER_USER" "$VIEWER_PASS" '{"IsAdministrator":false}'
user "$DIRECT_USER" "$DIRECT_PASS" '{"IsAdministrator":false,"EnableVideoPlaybackTranscoding":false,"EnablePlaybackRemuxing":false,"EnableAudioPlaybackTranscoding":false}'
for i in $(seq 1 90); do
  [ "$(j "$API/ScheduledTasks" | jq -r '[.[]|select(.Key=="RefreshLibrary")|.State][0]')" = Idle ] && break
  sleep 1
done
echo "EMBY_URL=$API"
sed 's/^/EMBY_/' "$ENVF"
