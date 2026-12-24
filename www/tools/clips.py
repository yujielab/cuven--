"""把拍好的原片压成网页用的：python3 www/tools/clips.py <原片文件夹> <素材文件夹> 名字=新名字[:封面取第几秒] …

原片是 名字-wide.mp4、名字-tall.mp4（竖的那版可以没有）。每段出三样：H.264 一份、HEVC 十比特一份（-h，一半大小，暗处过渡更匀）、封面 webp；竖的名字后面加 -t。
图存一年，换了内容一定换名字（cinema → cinema-2），index.html 里 data-clip 跟着改；有竖版的加 data-tall。
--card 压小一号（卡片里放的）；--hero 开场掀开手机的那段（开头多停一会儿，等字标先出来）。封面不写第几秒的取最后一帧：片子放完停在那里，封面和它是同一张。
每一帧都打上看不见的版权字样（mark.py）；画面不是我们自己的（苹果、Topaz 的片子）写 --plain，不打。"""
import importlib.util
import json
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

import cv2
import numpy as np

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('mark', os.path.join(os.path.dirname(os.path.abspath(__file__)), 'mark.py'))
mark = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mark)

args = [a for a in sys.argv[1:] if not a.startswith('--')]
card, plain, hero = '--card' in sys.argv, '--plain' in sys.argv, '--hero' in sys.argv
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
    want = (840 if tall else 1440) if card else (1440 if tall else 1920) if hero else (1080 if tall else 1920)
    W = min(w, want)
    H = round(h * W / w / 2) * 2
    size = f'scale={W}:{H}:flags=lanczos' + (',tpad=start_mode=clone:start_duration=0.7' if hero else '')
    # 图的几个像素是网页上的一个像素：整屏的按电脑 1440、手机 393 宽算，卡片按 820、320 宽算，开场和它那张静帧一样
    put = None if plain else mark.OnYuv(W, H, W / ((320 if tall else 820) if card else (514 if tall else 1280) if hero else (393 if tall else 1440)), mark.PHONE if tall else mark.WIDE)
    key = str(round(fps * 2))
    rate = (5 if card else 9) * (1.5 if fps > 40 else 1)
    limit = lambda k: ['-maxrate', f'{rate * k:.1f}M', '-bufsize', f'{rate * k * 2:.1f}M']
    raw = ['-f', 'rawvideo', '-pix_fmt', 'yuv420p10le', '-s', f'{W}x{H}', '-r', f'{fps:g}', '-i', '-']
    ff = ['nice', '-n', '5', 'ffmpeg', '-v', 'error', '-y', *raw]
    # 蓝色那一路压得细一点（offs）：字样很淡，压狠了就没了
    a = subprocess.Popen([*ff, '-vf', 'format=yuv420p', '-c:v', 'libx264', '-preset', 'slow', '-profile:v', 'high', '-crf', '21', *limit(1), '-x264-params', f'aq-mode=3:aq-strength=0.9:keyint={key}:scenecut=40:chroma-qp-offset={0 if plain else -6}', '-threads', '2', *TAG, f'{out}{name}.mp4'], stdin=subprocess.PIPE)
    b = subprocess.Popen([*ff, '-c:v', 'libx265', '-preset', 'medium', '-tag:v', 'hvc1', '-crf', '22', *limit(.62), '-x265-params', f'log-level=error:pools=2:aq-mode=3:keyint={key}:cbqpoffs={0 if plain else -6}', *TAG, f'{out}{name}-h.mp4'], stdin=subprocess.PIPE)
    take = subprocess.Popen(['ffmpeg', '-v', 'error', '-i', f, '-vf', size + ',format=yuv420p10le', '-f', 'rawvideo', '-'], stdout=subprocess.PIPE)
    n, one_ = W * H, W * H * 3
    while len(buf := take.stdout.read(one_)) == one_:
        if put:
            y = np.frombuffer(buf, np.uint16, n).reshape(H, W)
            u, v = (np.frombuffer(buf, np.uint16, n // 4, n * 2 + i * n // 2).reshape(H // 2, W // 2) for i in (0, 1))
            y, u = put(y, u, v)
            buf = y.tobytes() + u.tobytes() + buf[n * 2 + n // 2:]
        for p in (a, b):
            p.stdin.write(buf)
    for p in (a, b):
        p.stdin.close()
    if take.wait() or a.wait() or b.wait():
        sys.exit('没压成 ' + name)
    q = subprocess.run(['ffmpeg', '-v', 'error', '-ss', str(at if at >= 0 else max(0, sec - .08)), '-i', f, '-frames:v', '1', '-vf', size, '-f', 'image2pipe', '-c:v', 'png', '-'], stdout=subprocess.PIPE, check=True)
    still = cv2.imdecode(np.frombuffer(q.stdout, np.uint8), cv2.IMREAD_COLOR)
    mark.save(still if plain else mark.on_bgr(still, put.k, put.spec), f'{out}{name}.webp', 86)
    mb = lambda x: os.path.getsize(out + x) / 1e6
    return f'{name:16} {W}×{H} {fps:g} 帧 {sec:.1f} 秒  H.264 {mb(name + ".mp4"):.2f} MB  HEVC {mb(name + "-h.mp4"):.2f} MB  封面 {mb(name + ".webp") * 1000:.0f} KB'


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
