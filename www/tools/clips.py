"""把拍好的原片压成网页用的：python3 www/tools/clips.py <原片文件夹> <素材文件夹> 名字=新名字[:封面取第几秒] …

原片是 名字-wide.mp4、名字-tall.mp4（竖的那版可以没有）。每段出三样：H.264 一份、HEVC 十比特一份（-h，一半大小，暗处过渡更匀）、封面 webp；竖的名字后面加 -t。
图存一年，换了内容一定换名字（cinema → cinema-2），index.html 里 data-clip 跟着改；有竖版的加 data-tall。
--card 压小一号（卡片里放的）。封面不写第几秒的取最后一帧：片子放完停在那里，封面和它是同一张。"""
import json
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

args = [a for a in sys.argv[1:] if not a.startswith('--')]
card = '--card' in sys.argv
src, out = args[0], args[1].rstrip('/') + '/clip/'
TAG = ['-color_primaries', 'bt709', '-color_trc', 'bt709', '-colorspace', 'bt709', '-movflags', '+faststart', '-an']


def info(f):
    q = subprocess.run(['ffprobe', '-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=width,height,r_frame_rate:format=duration', '-of', 'json', f], capture_output=True, text=True, check=True)
    s = json.loads(q.stdout)
    v = s['streams'][0]
    a, b = map(int, v['r_frame_rate'].split('/'))
    return v['width'], v['height'], a / b, float(s['format']['duration'])


def one(j):
    f, name, at = j
    w, h, fps, sec = info(f)
    tall = h > w
    want = (840 if tall else 1440) if card else (1080 if tall else 1920)
    size = f'scale={min(w, want)}:-2:flags=lanczos'
    key = str(round(fps * 2))
    rate = (5 if card else 9) * (1.5 if fps > 40 else 1)
    limit = lambda k: ['-maxrate', f'{rate * k:.1f}M', '-bufsize', f'{rate * k * 2:.1f}M']
    ff = ['nice', '-n', '5', 'ffmpeg', '-v', 'error', '-y', '-i', f]
    subprocess.run([*ff, '-vf', size + ',format=yuv420p', '-c:v', 'libx264', '-preset', 'slow', '-profile:v', 'high', '-crf', '21', *limit(1), '-x264-params', f'aq-mode=3:aq-strength=0.9:keyint={key}:scenecut=40', '-threads', '2', *TAG, f'{out}{name}.mp4'], check=True)
    subprocess.run([*ff, '-vf', size + ',format=yuv420p10le', '-c:v', 'libx265', '-preset', 'medium', '-tag:v', 'hvc1', '-crf', '22', *limit(.62), '-x265-params', f'log-level=error:pools=2:aq-mode=3:keyint={key}', *TAG, f'{out}{name}-h.mp4'], check=True)
    subprocess.run(['ffmpeg', '-v', 'error', '-y', '-ss', str(at if at >= 0 else max(0, sec - .08)), '-i', f, '-frames:v', '1', '-vf', size, '-c:v', 'libwebp', '-quality', '84', f'{out}{name}.webp'], check=True)
    mb = lambda x: os.path.getsize(out + x) / 1e6
    return f'{name:16} {w}×{h} {fps:g} 帧 {sec:.1f} 秒  H.264 {mb(name + ".mp4"):.2f} MB  HEVC {mb(name + "-h.mp4"):.2f} MB  封面 {mb(name + ".webp") * 1000:.0f} KB'


jobs = []
for a in args[2:]:
    old, new = a.split('=')
    new, _, at = new.partition(':')
    at = float(at) if at else -1
    for kind, tail in (('wide', ''), ('tall', '-t')):
        f = f'{src}/{old}-{kind}.mp4'
        if os.path.exists(f):
            jobs.append((f, new + tail, at))
        elif kind == 'wide':
            sys.exit('没有 ' + f)
with ThreadPoolExecutor(2) as ex:
    for x in ex.map(one, jobs):
        print(x, flush=True)
