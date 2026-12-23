#!/usr/bin/env bash
# 起一台测试用的 Jellyfin，走完向导、建库、建用户；已经有了就只把它再开起来。
# 口令是当场随机编的，放在数据目录的 accounts.env 里（不进仓库），最后打印出来。
# 用法：start-jellyfin.sh <放哪儿> [端口，默认 18096]；镜像用 IMAGE 换
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="${1:?要一个目录}"
PORT="${2:-18096}"
NAME="${NAME:-cuven-test-jellyfin}"
IMAGE="${IMAGE:-jellyfin/jellyfin:latest}"
DATA="$ROOT/$NAME"
BASE="http://127.0.0.1:$PORT"
[ -d "$ROOT/library/media" ] || "$HERE/make-library.sh" "$ROOT/library" >/dev/null
mkdir -p "$DATA/config/config" "$DATA/cache"
ENVF="$DATA/accounts.env"
if [ ! -s "$ENVF" ]; then
  pw() { head -c 9 /dev/urandom | base64 | tr '+/' 'xy'; }
  printf 'ADMIN_USER=admin\nADMIN_PASS=%s\nVIEWER_USER=viewer\nVIEWER_PASS=%s\nDIRECT_USER=direct\nDIRECT_PASS=%s\n' "$(pw)" "$(pw)" "$(pw)" > "$ENVF"
fi
. "$ENVF"
if [ ! -s "$DATA/config/config/network.xml" ]; then
  cat > "$DATA/config/config/network.xml" <<X
<?xml version="1.0" encoding="utf-8"?>
<NetworkConfiguration xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">
  <BaseUrl>${BASE_PATH:-}</BaseUrl>
  <!-- 10.8 叫另外的名字 -->
  <HttpServerPortNumber>$PORT</HttpServerPortNumber>
  <PublicPort>$PORT</PublicPort>
  <InternalHttpPort>$PORT</InternalHttpPort>
  <PublicHttpPort>$PORT</PublicHttpPort>
  <AutoDiscovery>false</AutoDiscovery>
  <EnableRemoteAccess>true</EnableRemoteAccess>
</NetworkConfiguration>
X
fi
if [ -z "$(docker ps -q -f "name=^$NAME$")" ]; then
  docker rm "$NAME" >/dev/null 2>&1 || true
  docker run -d --name "$NAME" --network host --no-healthcheck -v "$DATA/config:/config" -v "$DATA/cache:/cache" \
    -v "$ROOT/library/media:/media:ro" "$IMAGE" >/dev/null
fi
API="$BASE${BASE_PATH:-}"
AUTH='MediaBrowser Client="cuven-test", Device="setup", DeviceId="cuven-setup", Version="1.0"'
j() { curl -sS --fail-with-body --noproxy '*' -m 60 -H "Content-Type: application/json" -H "Authorization: $AUTH${TOKEN:+, Token=\"$TOKEN\"}" "$@"; }
for i in $(seq 1 120); do
  j "$API/System/Info/Public" 2>/dev/null | grep -q '"Version"' && break
  sleep 1
done
if j "$API/System/Info/Public" | grep -q '"StartupWizardCompleted":false'; then
  for i in $(seq 1 60); do j "$API/Startup/User" >/dev/null 2>&1 && break; sleep 1; done
  j -X POST "$API/Startup/Configuration" -d '{"UICulture":"zh-CN","MetadataCountryCode":"CN","PreferredMetadataLanguage":"zh"}'
  j "$API/Startup/User" >/dev/null
  j -X POST "$API/Startup/User" -d "{\"Name\":\"$ADMIN_USER\",\"Password\":\"$ADMIN_PASS\"}"
  j -X POST "$API/Startup/RemoteAccess" -d '{"EnableRemoteAccess":true,"EnableAutomaticPortMapping":false}'
  j -X POST "$API/Startup/Complete"
fi
login() { j -X POST "$API/Users/AuthenticateByName" -d "{\"Username\":\"$1\",\"Pw\":\"$2\"}"; }
TOKEN="$(login "$ADMIN_USER" "$ADMIN_PASS" | jq -r .AccessToken)"
if [ "$(j "$API/Library/VirtualFolders" | jq length)" = 0 ]; then
  # 不联网取资料：测的是接口，不是 TMDB
  lib() { # 名字 类型（混合的留空） 目录…
    local opt; opt="$(jq -n '{LibraryOptions:{Enabled:true,EnableRealtimeMonitor:false,PathInfos:($ARGS.positional|map({Path:.})),SaveLocalMetadata:false,EnableAutomaticSeriesGrouping:true,
      TypeOptions:[{Type:"Movie"},{Type:"Series"},{Type:"Season"},{Type:"Episode"}]|map(.+{MetadataFetchers:[],ImageFetchers:["Screen Grabber","Embedded Image Extractor"]})}}' --args "${@:3}")"
    j -X POST "$API/Library/VirtualFolders?name=$(jq -rn --arg n "$1" '$n|@uri')${2:+&collectionType=$2}&refreshLibrary=false" -d "$opt"
  }
  lib 电影 movies /media/movies
  lib 剧集 tvshows /media/shows /media/shows2
  lib 混合 "" /media/mixed
  lib 音乐 music /media/music
  j -X POST "$API/Library/Refresh"
fi
user() { # 名字 口令 策略里要改的几项（JSON）
  local id; id="$(j "$API/Users" | jq -r --arg n "$1" '.[]|select(.Name==$n)|.Id')"
  [ -n "$id" ] && return
  id="$(j -X POST "$API/Users/New" -d "{\"Name\":\"$1\",\"Password\":\"$2\"}" | jq -r .Id)"
  j "$API/Users/$id" | jq --argjson p "$3" '.Policy + $p' | j -X POST "$API/Users/$id/Policy" -d @-
}
user "$VIEWER_USER" "$VIEWER_PASS" '{"IsAdministrator":false}'
user "$DIRECT_USER" "$DIRECT_PASS" '{"IsAdministrator":false,"EnableVideoPlaybackTranscoding":false,"EnablePlaybackRemuxing":false,"EnableAudioPlaybackTranscoding":false}'
for i in $(seq 1 90); do
  [ "$(j "$API/ScheduledTasks?isHidden=false" | jq -r '[.[]|select(.Key=="RefreshLibrary")|.State][0]')" = Idle ] && break
  sleep 1
done
echo "JELLYFIN_URL=$API"
sed 's/^/JELLYFIN_/' "$ENVF"
