#!/usr/bin/env bash
# 做一个小片库给 Emby / Jellyfin 认（几段十来秒的测试图，名字照真的取）。做过的不重做。
# 用法：make-library.sh <放哪儿>（需要 ffmpeg、mkvmerge）
set -euo pipefail
export LC_ALL=C.UTF-8          # mkvmerge 不认别的编码下的中文路径
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="${1:?要一个目录}"
mkdir -p "$OUT/raw" "$OUT/media"
cd "$OUT/raw"
q() { ffmpeg -hide_banner -loglevel error -nostdin -y "$@"; }
mk() { [ -s "$1" ] || { echo "· $1" >&2; "${@:2}"; }; }

subs() {
  cat > en.srt <<'S'
1
00:00:01,000 --> 00:00:03,500
Hello <i>world</i>

2
00:00:05,000 --> 00:00:07,000
Second cue
with two lines
S
  cat > zh.srt <<'S'
1
00:00:01,000 --> 00:00:03,500
第一句

2
00:00:05,000 --> 00:00:07,000
第二句
S
  cat > zh.ass <<'S'
[Script Info]
ScriptType: v4.00+

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Arial,40,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,0,2,10,10,10,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:02.00,0:00:04.00,Default,,0,0,0,,{\an8}中文字幕 第一句
S
}
[ -s zh.ass ] || subs

tone() { q -f lavfi -i "sine=440:sample_rate=48000:duration=20" -filter_complex "[0]pan=5.1|c0=c0|c1=c0|c2=0.5*c0|c3=0.2*c0|c4=c0|c5=c0[a]" -map "[a]" -c:a pcm_s24le "$1"; }
mk pcm51.wav tone pcm51.wav
mk eac3.eac3 q -i pcm51.wav -c:a eac3 -b:a 640k eac3.eac3
mk ac3.ac3 q -i pcm51.wav -c:a ac3 -b:a 448k ac3.ac3
mk dts.dts q -i pcm51.wav -c:a dca -strict -2 -b:a 1509k dts.dts
mk truehd.thd q -i pcm51.wav -c:a truehd -strict -2 truehd.thd
mk aac.m4a q -i pcm51.wav -ac 2 -c:a aac -b:a 160k aac.m4a

HDR="colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400:hdr10=1:repeat-headers=1"
hevc() { q -f lavfi -i "testsrc2=size=$2:rate=24000/1001,format=yuv420p10le" -t "$3" -c:v libx265 -preset ultrafast -x265-params "log-level=error:keyint=48:min-keyint=48:$4" -pix_fmt yuv420p10le "$1"; }
avc() { q -f lavfi -i "testsrc2=size=$2:rate=25,format=yuv420p" -t "$3" -c:v libx264 -preset veryfast -b:v "$4" -x264-params "keyint=50:min-keyint=50" "$1"; }
mk hdr4k.hevc hevc hdr4k.hevc 3840x2160 20 "$HDR"
mk hdr1080.hevc hevc hdr1080.hevc 1920x1080 20 "$HDR"
mk avc1080.h264 avc avc1080.h264 1920x1080 20 3M
mk avc720.h264 avc avc720.h264 1280x720 20 1500k

M="$OUT/media/movies" S="$OUT/media/shows" S2="$OUT/media/shows2" X="$OUT/media/mixed" U="$OUT/media/music"
mkdir -p "$M/Dune (2021) [tmdbid-438631]" "$M/Blade Runner 2049 (2017)" "$M/流浪地球 (2019)" "$M/Remote (2020)" "$M/Empty (2001)" \
  "$S/Severance (2022) [tmdbid-95396]/Season 01" "$S/Severance (2022) [tmdbid-95396]/Season 02" "$S/Severance (2022) [tmdbid-95396]/Specials" "$S/Dark (2017)/Season 1" "$S/Flat (2018)" "$S2/Dark (2017)/Season 1" "$S2/Dark (2017)/Season 2" \
  "$X/Heat (1995)" "$X/Chernobyl (2019)/Season 01" "$U/Artist/Album"

D="$M/Dune (2021) [tmdbid-438631]"
mk "$D/Dune (2021) [tmdbid-438631] - 2160p.mkv" mkvmerge -q -o "$D/Dune (2021) [tmdbid-438631] - 2160p.mkv" hdr4k.hevc \
  --language 0:eng --track-name 0:"English DD+ 5.1" eac3.eac3 --language 0:chi --track-name 0:"国语" ac3.ac3 \
  --language 0:eng --track-name 0:"English" en.srt --language 0:chi --track-name 0:"简体中文" --default-track-flag 0:no zh.ass
mk "$D/Dune (2021) [tmdbid-438631] - 1080p.mp4" q -r 25 -i avc1080.h264 -i aac.m4a -c copy -movflags +faststart "$D/Dune (2021) [tmdbid-438631] - 1080p.mp4"

B="$M/Blade Runner 2049 (2017)/Blade.Runner.2049.2017.1080p.BluRay.DTS.x264-CUVEN"
mk "$B.mkv" mkvmerge -q -o "$B.mkv" avc1080.h264 --language 0:eng dts.dts
[ -s "$B.zh-CN.srt" ] || cp zh.srt "$B.zh-CN.srt"
[ -s "$B.en.forced.srt" ] || cp en.srt "$B.en.forced.srt"

# 十二分钟的：短片（不到五分钟）两边都不记续播位置；转码的活也要放得久一点才看得见
long() { q -f lavfi -i "color=c=0x203040:size=1280x720:rate=24,format=yuv420p" -f lavfi -i "sine=330:sample_rate=48000" -t 720 -c:v libx264 -preset ultrafast -x264-params "keyint=48:min-keyint=48" -c:a dca -strict -2 -ac 2 -b:a 768k "$1"; }
mkdir -p "$M/Arrival (2016)"
mk long.mkv long long.mkv
[ -s pgs.sup ] || node "$HERE/make-sup.mjs" pgs.sup
A="$M/Arrival (2016)/Arrival.2016.720p.BluRay.DTS.x264.mkv"
mk "$A" mkvmerge -q -o "$A" --language 1:eng long.mkv --language 0:chi --track-name 0:"中英双语" --default-track-flag 0:yes pgs.sup

# 本机放不了、要请服务器重新编码的：XviD 的 AVI；MPEG-2 的 MKV，里面带着文字字幕，外面还有名字起得随便的字幕
old() { q -f lavfi -i "testsrc2=size=640x480:rate=25" -i aac.m4a -t 20 -c:v mpeg4 -vtag XVID -b:v 1M -c:a libmp3lame -b:a 128k "$1"; }
dvd() { q -f lavfi -i "color=c=0x402030:size=1280x720:rate=25,format=yuv420p" -f lavfi -i "sine=220:sample_rate=48000" -t 720 -c:v mpeg2video -b:v 1M -c:a ac3 -ac 2 -b:a 192k "$1"; }
O="$M/Old Film (1999)/Old.Film.1999.DVDRip.XviD-CUVEN.avi" C="$M/Concert (2005)/Concert.2005.720p.HDTV.MPEG-2"
mkdir -p "${O%/*}" "${C%/*}" "$M/Small (2022)"
mk "$O" old "$O"
mk dvd.mkv dvd dvd.mkv
mk "$C.mkv" mkvmerge -q -o "$C.mkv" --language 1:eng dvd.mkv --language 0:eng --track-name 0:"English" en.srt --language 0:chi --track-name 0:"简体中文" --default-track-flag 0:no zh.ass
[ -s "$C.简体&英文.ass" ] || cp zh.ass "$C.简体&英文.ass"
[ -s "$C.cht.srt" ] || cp zh.srt "$C.cht.srt"
[ -s "$C.srt" ] || cp zh.srt "$C.srt"
# AV1：有硬解的机型本机放，没有的请服务器转
av1() { SVT_LOG=1 q -f lavfi -i "testsrc2=size=1280x720:rate=24,format=yuv420p" -i aac.m4a -t 20 -c:v libsvtav1 -preset 12 -crf 45 -c:a libopus -b:a 96k "$1"; }
mk "$M/Small (2022)/Small.2022.mkv" av1 "$M/Small (2022)/Small.2022.mkv"

# 名字里没有规格：要靠服务器报的媒体流补上
W="$M/流浪地球 (2019)/流浪地球.2019.mkv"
mk "$W" mkvmerge -q -o "$W" hdr1080.hevc --language 0:chi --track-name 0:"TrueHD 5.1" truehd.thd --language 0:chi ac3.ac3
# 长一点的 HEVC + DTS，每到整两秒「嘀」一声：看转码以后跳着放时间对不对。不放进片库，测试时才临时加进去
jump() {
  local a=(hdr1080.hevc.mkv); mkvmerge -q -o "${a[0]}" --default-duration 0:24000/1001p hdr1080.hevc
  for _ in $(seq 9); do a+=("+${a[0]}"); done
  mkvmerge -q -o jump.v.mkv "${a[@]}"
  q -i jump.v.mkv -f lavfi -i "aevalsrc=if(lt(mod(t\,2)\,0.1)\,0.8*sin(2*PI*1000*t)\,0):s=48000:d=200" -map 0:v -map 1:a -c:v copy -c:a dca -strict -2 -ac 2 -b:a 768k "$1"
  rm -f jump.v.mkv "${a[0]}"
}
mk jump.mkv jump jump.mkv
# 杜比视界的样片要另外做（RPU 不是 ffmpeg 6 能写的）：放在 raw/dv81.mkv、raw/dv5.mkv 就一起收
for d in "dv81:Oppenheimer:2023" "dv5:Wicked:2024"; do
  IFS=: read -r f t y <<< "$d"
  [ -s "$f.mkv" ] && [ ! -s "$M/$t ($y)/$t.$y.mkv" ] && mkdir -p "$M/$t ($y)" && cp "$f.mkv" "$M/$t ($y)/$t.$y.mkv"
done
# .strm：一行地址，服务器自己不存片子
[ -s "$M/Remote (2020)/Remote (2020).strm" ] || echo "${STRM_URL:-http://127.0.0.1:18090/remote.mp4}" > "$M/Remote (2020)/Remote (2020).strm"
[ -e "$M/Empty (2001)/readme.txt" ] || echo "nothing to play" > "$M/Empty (2001)/readme.txt"

ep() { mk "$1" mkvmerge -q -o "$1" avc720.h264 --language 0:eng ac3.ac3; }
T="$S/Severance (2022) [tmdbid-95396]"
for e in 01 02 03; do ep "$T/Season 01/Severance S01E$e.mkv"; done
[ -s "$T/Season 01/Severance S01E01.zh-CN.srt" ] || cp zh.srt "$T/Season 01/Severance S01E01.zh-CN.srt"
[ -s "$T/Season 01/Severance S01E01.en.srt" ] || cp en.srt "$T/Season 01/Severance S01E01.en.srt"
ep "$T/Season 02/Severance S02E01.mkv"
ep "$T/Season 02/Severance S02E02-E03.mkv"
ep "$T/Specials/Severance S00E01.mkv"
ep "$S/Dark (2017)/Season 1/Dark - S01E01 - Secrets.mkv"
# 同一部剧分在两块盘上：第一季两边各有一集，第二季只在另一边。两边写着同一个编号，服务器才会并成一部
one() { mk "$1" q -r 25 -i avc1080.h264 -i aac.m4a -c copy -movflags +faststart "$1"; }
one "$S2/Dark (2017)/Season 1/Dark - S01E02 - Lies.mp4"
one "$S2/Dark (2017)/Season 2/Dark - S02E01 - Beginnings.mp4"
for d in "$S" "$S2"; do
  [ -s "$d/Dark (2017)/tvshow.nfo" ] || echo '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><tvshow><title>Dark</title><year>2017</year><uniqueid type="tmdb" default="true">70523</uniqueid></tvshow>' > "$d/Dark (2017)/tvshow.nfo"
done
ep "$X/Chernobyl (2019)/Season 01/Chernobyl S01E01.mkv"
mk "$X/Heat (1995)/Heat (1995).mp4" q -r 25 -i avc720.h264 -i aac.m4a -c copy -movflags +faststart "$X/Heat (1995)/Heat (1995).mp4"
mk "$U/Artist/Album/01 Track.m4a" q -i aac.m4a -c copy -metadata title=Track -metadata artist=Artist -metadata album=Album "$U/Artist/Album/01 Track.m4a"
# 没有季目录、集直接放在剧目录里的
ep "$S/Flat (2018)/Flat S01E01.mkv"
ep "$S/Flat (2018)/Flat S01E02.mkv"

# 资料走 NFO 和旁边的图：不用联网，两边都认
pic() { q -f lavfi -i "color=c=$2:size=$3" -frames:v 1 "$1"; }
mk "$D/poster.jpg" pic "$D/poster.jpg" 0x8a5a2b 1000x1500
mk "$D/fanart.jpg" pic "$D/fanart.jpg" 0x2b5a8a 1920x1080
mk "$D/clearlogo.png" pic "$D/clearlogo.png" 0xffffff 800x310
mk "$T/poster.jpg" pic "$T/poster.jpg" 0x2b8a5a 1000x1500
mk "$T/season02-poster.jpg" pic "$T/season02-poster.jpg" 0x5a2b8a 1000x1500
if [ ! -s "$D/movie.nfo" ]; then
  { echo '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><movie><title>沙丘</title><originaltitle>Dune: Part One</originaltitle><year>2021</year><premiered>2021-09-15</premiered>'
    echo '<plot>天赋异禀的保罗前往宇宙中最危险的星球。</plot><rating>7.8</rating><runtime>155</runtime><genre>科幻</genre><genre>冒险</genre>'
    echo '<uniqueid type="tmdb" default="true">438631</uniqueid><uniqueid type="imdb">tt1160419</uniqueid><director>Denis Villeneuve</director><credits>Jon Spaihts</credits>'
    n=0; for a in "Timothée Chalamet:Paul Atreides" "Rebecca Ferguson:Lady Jessica" "Oscar Isaac:Duke Leto" "Josh Brolin:Gurney" "Stellan Skarsgård:Baron" "Dave Bautista:Rabban" "Zendaya:Chani" \
      "Jason Momoa:Duncan" "Javier Bardem:Stilgar" "Sharon Duncan-Brewster:Liet Kynes" "Charlotte Rampling:Mohiam" "张震:岳医生" "Stephen McKinley Henderson:Thufir" "David Dastmalchian:Piter"; do
      echo "<actor><name>${a%%:*}</name><role>${a#*:}</role><type>Actor</type><order>$n</order></actor>"; n=$((n + 1)); done
    echo '</movie>'; } > "$D/movie.nfo"
fi
[ -s "$T/tvshow.nfo" ] || cat > "$T/tvshow.nfo" <<'N'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?><tvshow><title>人生切割术</title><originaltitle>Severance</originaltitle><year>2022</year><premiered>2022-02-17</premiered>
<plot>工作和生活的记忆被切成两半。</plot><rating>8.4</rating><genre>剧情</genre><genre>悬疑</genre><uniqueid type="tmdb" default="true">95396</uniqueid><uniqueid type="imdb">tt11280740</uniqueid>
<actor><name>Adam Scott</name><role>Mark</role><type>Actor</type><order>0</order></actor></tvshow>
N
[ -s "$T/Season 01/Severance S01E01.nfo" ] || cat > "$T/Season 01/Severance S01E01.nfo" <<'N'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?><episodedetails><title>Good News About Hell</title><season>1</season><episode>1</episode><plot>马克升了职。</plot><aired>2022-02-17</aired></episodedetails>
N
[ -s "$OUT/raw/remote.mp4" ] || cp "$D/Dune (2021) [tmdbid-438631] - 1080p.mp4" "$OUT/raw/remote.mp4"
find "$OUT/media" -type f | sort
