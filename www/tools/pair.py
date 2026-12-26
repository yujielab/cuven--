"""前后对比的两条片子叠成一条：python3 www/tools/pair.py <原片> <增强后> <素材文件夹> 新名字 [--from 第几帧] [--cover]

上半幅是原片，下半幅是增强后，一个解码器一起放：网页上怎么拖，线两边都是同一帧（site.js 里 data-ba 那段）。
两条片子要一样多帧，按帧对齐，不看各自写的时间。出三样，都在 clip/ 下：H.264、HEVC 十比特（-h）、叠着的静帧 webp（头一帧）。
片子是循环放的：--from 写一个换镜头的地方，从那儿放起，前面那截挪到最后；头一帧挑最看得出差别的。
--cover 另出一张 img/ 下的封面，左半边原片、右半边增强后：脚本还没跑、或者没有脚本时看的是它。
四边各裁掉一点（1.2%）：老胶片翻拍的边上有黑条。图存一年，换了内容一定换名字。"""
import os
import subprocess
import sys

args = [a for a in sys.argv[1:] if not a.startswith('--')]
start = int(sys.argv[sys.argv.index('--from') + 1]) if '--from' in sys.argv else 0
if start:
    args.remove(str(start))
before, after, out, name = args
clip, img = f'{out.rstrip("/")}/clip/{name}', f'{out.rstrip("/")}/img/{name}'
TAG = ['-color_primaries', 'bt709', '-color_trc', 'bt709', '-colorspace', 'bt709', '-movflags', '+faststart', '-an']


def frames(f):
    q = subprocess.run(['ffprobe', '-v', 'error', '-count_packets', '-select_streams', 'v:0', '-show_entries', 'stream=nb_read_packets', '-of', 'csv=p=0', f], capture_output=True, text=True, check=True)
    return int(q.stdout.strip().rstrip(','))


n, m = frames(before), frames(after)
if n != m:
    sys.exit(f'两条片子帧数不一样：{n}、{m}，对不齐')


def side(i, how, tag):
    """第 i 条：裁边、放到 1920×1080、把开头那截挪到最后"""
    s = f'[{i}:v]crop=trunc(iw*.976/2)*2:trunc(ih*.976/2)*2,scale=1920:1080:flags={how},setsar=1,setpts=N/(30*TB),fps=30'
    if not start:
        return s + f'[{tag}]'
    return s + f',split[{tag}1][{tag}2];[{tag}1]trim=start_frame={start},setpts=PTS-STARTPTS[{tag}3];[{tag}2]trim=end_frame={start},setpts=PTS-STARTPTS[{tag}4];[{tag}3][{tag}4]concat=n=2:v=1[{tag}]'


both = side(0, 'bicubic', 'a') + ';' + side(1, 'lanczos', 'b')
ff = ['nice', '-n', '5', 'ffmpeg', '-v', 'error', '-y', '-i', before, '-i', after, '-filter_complex']
jobs = [
    [*ff, both + ';[a][b]vstack,format=yuv420p', '-c:v', 'libx264', '-preset', 'medium', '-profile:v', 'high', '-crf', '25', '-maxrate', '9M', '-bufsize', '18M', '-x264-params', 'aq-mode=3:keyint=60', '-threads', '2', *TAG, clip + '.mp4'],
    [*ff, both + ';[a][b]vstack,format=yuv420p10le', '-c:v', 'libx265', '-preset', 'fast', '-tag:v', 'hvc1', '-crf', '25', '-maxrate', '5M', '-bufsize', '10M', '-x265-params', 'log-level=error:pools=2:aq-mode=3:keyint=60', *TAG, clip + '-h.mp4'],
    [*ff, both + ';[a][b]vstack', '-frames:v', '1', '-c:v', 'libwebp', '-quality', '80', clip + '.webp'],
]
if '--cover' in sys.argv:
    jobs.append([*ff, both + ';[a]crop=960:1080:0:0[l];[b]crop=960:1080:960:0[r];[l][r]hstack', '-frames:v', '1', '-c:v', 'libwebp', '-quality', '84', img + '.webp'])
for p in [subprocess.Popen(j) for j in jobs]:
    if p.wait():
        sys.exit('没压成')
size = lambda f: f'{os.path.getsize(f) / 1e6:.2f} MB'
print(f'{name}  {n} 帧 {n / 30:.1f} 秒  H.264 {size(clip + ".mp4")}  HEVC {size(clip + "-h.mp4")}  静帧 {size(clip + ".webp")}')
