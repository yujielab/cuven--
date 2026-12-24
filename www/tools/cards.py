"""画卡片里用的几样（都是原创，不用别人的画面）：

  python3 www/tools/cards.py <素材文件夹> [plane|night|lock|gone …]      要 numpy、scipy、Pillow、ffmpeg

  plane  img/card-plane-1.webp   飞机舷窗，外面是傍晚的云海
  night  img/card-night-1.webp   字幕那张、电影票上用的夜景（要先有 tools/scene.py 画的两层）
  lock   clip/lock*.mp4、.webp    粒子拼的锁，慢慢转，一道光来回扫；首尾接得上
  gone   clip/gone*.mp4、.webp    粒子拼的云，散掉，再聚回来；首尾接得上
"""
import os
import subprocess
import sys

import numpy as np
from PIL import Image, ImageDraw, ImageFilter
from scipy.ndimage import gaussian_filter, zoom

OUT = sys.argv[1].rstrip('/') + '/'
W, H = 1640, 1060


def smooth(a, b, v):
    t = np.clip((v - a) / (b - a), 0, 1)
    return t * t * (3 - 2 * t)


def col(h): return np.array([int(h[i:i + 2], 16) for i in (1, 3, 5)], np.float32) / 255


def ramp(v, stops):
    out = np.zeros(v.shape + (3,), np.float32) + col(stops[0][1])
    for (a, ca), (b, cb) in zip(stops, stops[1:]):
        t = np.clip((v - a) / (b - a), 0, 1)[..., None]
        out = np.where((v >= a)[..., None], col(ca) + (col(cb) - col(ca)) * t, out)
    return out


def plane():
    """傍晚的云海：越靠近天边越密，朝着太阳的一面是暖的"""
    r = np.random.default_rng(4)
    y, x = np.mgrid[0:H, 0:W].astype(np.float32)
    u, v = x / W, y / H
    hz = .585
    sun = (.655, .560)
    img = ramp(v, [(0, '#101a4a'), (.20, '#27307a'), (.36, '#6a4a98'), (.47, '#cf6d86'), (.545, '#ff9d6e'), (hz, '#ffd9a0')])
    d = np.hypot((u - sun[0]) * W / H, v - sun[1])
    img += (np.exp(-(d / .05) ** 1.2) * .9 + np.exp(-(d / .22) ** 1.1) * .45)[..., None] * col('#ffcf96')

    def cells(n): return zoom(r.random((n, n)).astype(np.float32), 1024 / n, order=3, mode='wrap')
    tile = sum(cells(n) * a for n, a in ((8, .5), (16, .27), (32, .15), (64, .08), (128, .045)))
    tile = (tile - tile.min()) / (tile.max() - tile.min())

    def at(a, b): return tile[(np.floor(b).astype(int)) % 1024, (np.floor(a).astype(int)) % 1024]
    # 天上几缕薄云
    c = smooth(.52, .80, at(u * 900 + 80, v * 3600)) * smooth(.05, .30, v) * smooth(hz, .42, v)
    img = img * (1 - c[..., None] * .45) + c[..., None] * .45 * (col('#ffb48f') * (.55 + .9 * np.exp(-(d / .35)))[..., None])
    # 云海：一层压一层，从天边往近处铺
    for i, base in enumerate(np.concatenate([np.linspace(0, .085, 16) ** 1.0, np.linspace(.095, .44, 18)])):
        k = base / .44
        amp, freq = .006 + .078 * k ** 1.15, 2300 * (1 - k) ** 1.6 + 330
        line = hz + base - amp * (at(u[0] * freq + i * 211, np.full(W, i * 97.)) * 1.7 - .35)
        dd = v - line[None, :]
        body = smooth(-.0012 - .004 * k, .0022 + .012 * k, dd + (at(u * freq * 1.9 + i * 57, v * 2600 + i * 31) - .5) * amp * .55)
        lit = np.exp(-np.maximum(dd, 0) / (.010 + .055 * k)) * (.55 + .9 * at(u * freq * 1.3 + i * 77, v * 1700 + i * 13))
        warm = np.exp(-np.abs(u - sun[0]) / (.16 + .30 * k))
        shade = col('#4b4486') * (1 - k) + col('#1d2352') * k
        top = (col('#ffd7ae') * (1 - k) + col('#ff9d86') * k) * (.42 + .75 * warm[..., None])
        cc = shade + (top - shade) * np.clip(lit, 0, 1)[..., None]
        img = img * (1 - body[..., None]) + cc * body[..., None]
    img += np.exp(-(np.abs(v - hz) / .035) ** 1.4)[..., None] * col('#ffb27a') * .22 * np.exp(-np.abs(u - sun[0]) / .35)[..., None]
    # 机翼
    S = 3
    m = Image.new('L', (W * S, H * S), 0)
    g = ImageDraw.Draw(m)
    g.polygon([(a * W * S, b * H * S) for a, b in ((.700, 1.02), (.470, .706), (.4555, .640), (.4635, .638), (.4850, .694), (.86, .90), (.92, 1.02))], fill=255)
    wing = np.asarray(m.resize((W, H), Image.LANCZOS), np.float32) / 255
    wc = col('#141a3c') + (col('#ff9a78') - col('#141a3c')) * (np.exp(-np.abs((v - .70) - (u - .48) * .52) / .010) * .55 + .06)[..., None]
    img = img * (1 - wing[..., None]) + wc * wing[..., None]
    lt = np.hypot((u - .4595) * W, (v - .640) * H)
    img += (np.exp(-(lt / 5) ** 2) * 1.2 + np.exp(-(lt / 34) ** 1.2) * .5)[..., None] * col('#ff5a4a')
    # 客舱：暗的，窗边被晚霞照亮
    cx, cy, a, b, n = .5 * W, .490 * H, 272., 372., 3.0

    def se(k, ox=0, oy=0): return (np.abs((x - cx - ox) / (a * k)) ** n + np.abs((y - cy - oy) / (b * k)) ** n) ** (1 / n)
    e, i2 = se(1.0), se(.845, 3, 6)
    glow = np.exp(-np.maximum(e - 1, 0) * 2.4)
    wall = ramp(v, [(0, '#1b1f33'), (.5, '#262a40'), (1, '#151829')]) * (.82 + .18 * np.cos((u - .5) * 3))[..., None] + glow[..., None] * col('#c9685a') * .30
    for s in (.115, .885):
        q = (u - s) * W
        wall *= (1 - .45 * np.exp(-(q / 3.) ** 2))[..., None]
        wall += (np.exp(-((q - 5) / 3.) ** 2) * .05)[..., None]
    ang = np.arctan2(y - cy, x - cx)
    bez = ramp(np.clip((e - .845) / .28, 0, 1), [(0, '#5a4a63'), (.35, '#3a3b57'), (.75, '#4a4b68'), (1, '#22253c')])
    bez = bez * (.80 + .42 * np.clip(-np.sin(ang), -.6, 1))[..., None] + (np.exp(-((e - 1.10) / .012) ** 2) * (.10 + .30 * np.clip(-np.sin(ang), 0, 1)))[..., None] * col('#cfd4ff')
    # 窗框里侧：对着太阳的那边亮
    side = np.clip((1.0 - e) / .13, 0, 1)
    bez += (smooth(1.02, .86, e) * (.18 + .62 * np.clip(-np.cos(ang - .1), 0, 1)))[..., None] * col('#ff9d78') * .62
    f = wall
    rim = smooth(1.135, 1.128, e)[..., None]
    f = f * (1 - rim) + bez * rim
    sh = np.exp(-np.maximum(se(1.12, 0, 16) - 1, 0) * 26) * (1 - rim[..., 0])
    f *= (1 - .45 * sh)[..., None]
    pane = smooth(1.004, .996, i2)[..., None]
    f = f * (1 - pane) + img * pane
    f *= (1 - .55 * np.exp(-((i2 - 1.0) / .012) ** 2))[..., None]
    # 玻璃：一道浅浅的反光，底下的小孔
    ref = smooth(.02, 0, np.abs((u - .5) + (v - .5) * .42 + .115)) * .05 + smooth(.012, 0, np.abs((u - .5) + (v - .5) * .42 + .075)) * .035
    f += (ref * pane[..., 0])[..., None]
    hole = np.hypot(x - cx - 3, y - cy - b * .845 + 34)
    f = f * (1 - .75 * smooth(6, 4.4, hole))[..., None]
    f += side[..., None] * 0
    f *= (1 - .55 * smooth(.45, 1.05, np.hypot((u - .5) * 1.25, v - .5) * 1.3))[..., None]
    f += r.normal(0, .0045, (H, W, 1))
    Image.fromarray((np.clip(f, 0, 1) * 255).astype(np.uint8)).save(OUT + 'img/card-plane-1.webp', quality=88, method=6)


def night():
    far, who = (Image.open(OUT + f'img/{n}.webp').convert(m) for n, m in (('win-far-2', 'RGBA'), ('win-who-2', 'RGBA')))
    far.alpha_composite(who)
    w = round(1152 * W / H)
    x = round((2048 - w) * .42)
    far.convert('RGB').crop((x, 0, x + w, 1152)).resize((W, H), Image.LANCZOS).save(OUT + 'img/card-night-1.webp', quality=88, method=6)


# ── 粒子
VW, VH = 1440, 930
FRAMES = int(os.environ.get('FRAMES', 210))     # 先看样子时写小一点


def splat(p, c, scale, cy=0.):
    """点按远近投到画面上，加起来；再加两层光晕"""
    z = 5.2 / (5.2 - p[:, 2])
    x, y = VW / 2 + p[:, 0] * scale * z, VH / 2 - (p[:, 1] - cy) * scale * z
    i, j = np.floor(x).astype(int), np.floor(y).astype(int)
    fx, fy = x - i, y - j
    buf = np.zeros((VH * VW, 3), np.float32)
    for dx, dy, w in ((0, 0, (1 - fx) * (1 - fy)), (1, 0, fx * (1 - fy)), (0, 1, (1 - fx) * fy), (1, 1, fx * fy)):
        a, b = i + dx, j + dy
        ok = (a >= 0) & (a < VW) & (b >= 0) & (b < VH)
        k = (b * VW + a)[ok]
        for ch in range(3):
            buf[:, ch] += np.bincount(k, (c[:, ch] * w)[ok], VW * VH).astype(np.float32)
    f = buf.reshape(VH, VW, 3)
    core = np.stack([gaussian_filter(f[..., ch], .75) for ch in range(3)], -1)
    s = f[:, :].reshape(VH // 6, 6, VW // 6, 6, 3).mean((1, 3))
    halo = sum(np.stack([gaussian_filter(s[..., ch], g) for ch in range(3)], -1) * k for g, k in ((2.2, .55), (9, .55)))
    halo = np.stack([zoom(halo[..., ch], 6, order=1) for ch in range(3)], -1)
    return core * 1.5 + halo


def tint(v):
    v = np.clip(v, 0, 1.6)[:, None]
    return col('#0a2bff') * .30 * v + col('#2f8dff') * .55 * v ** 1.6 + col('#dff3ff') * .60 * v ** 3.2


def turn(p, a, b=0.):
    x, y, z = p.T
    x, z = x * np.cos(a) + z * np.sin(a), -x * np.sin(a) + z * np.cos(a)
    return np.stack([x, y * np.cos(b) - z * np.sin(b), y * np.sin(b) + z * np.cos(b)], 1)


def film(name, frames, make, cover):
    pipes = [subprocess.Popen(['ffmpeg', '-v', 'error', '-y', '-f', 'rawvideo', '-pix_fmt', 'rgb48le', '-s', f'{VW}x{VH}', '-r', '30', '-i', '-', *a, '-color_primaries', 'bt709', '-color_trc', 'bt709', '-colorspace', 'bt709', '-movflags', '+faststart', '-an', OUT + f'clip/{name}{s}.mp4'], stdin=subprocess.PIPE)
             for s, a in (('', ['-vf', 'scale=out_color_matrix=bt709,format=yuv420p', '-c:v', 'libx264', '-preset', 'slow', '-crf', '22', '-maxrate', '6M', '-bufsize', '12M']),
                          ('-h', ['-vf', 'scale=out_color_matrix=bt709,format=yuv420p10le', '-c:v', 'libx265', '-preset', 'medium', '-tag:v', 'hvc1', '-crf', '25', '-maxrate', '4M', '-bufsize', '8M', '-x265-params', 'log-level=error:pools=2:keyint=60:colorprim=bt709:transfer=bt709:colormatrix=bt709']))]
    for i in range(frames):
        f = np.clip(make(i / frames), 0, None)
        f = 1 - np.exp(-f * 1.25)
        if i == round(frames * cover):
            Image.fromarray((np.clip(f, 0, 1) * 255).astype(np.uint8)).save(OUT + f'clip/{name}.webp', quality=82, method=6)
        b = (np.clip(f, 0, 1) * 65535).astype('<u2').tobytes()
        for p in pipes:
            p.stdin.write(b)
    for p in pipes:
        p.stdin.close()
        p.wait()
    print(name, frames, '帧', *(os.path.getsize(OUT + f'clip/{name}{s}') // 1000 for s in ('.mp4', '-h.mp4', '.webp')), 'KB')


def lock():
    r = np.random.default_rng(11)
    # 锁身：圆角方盒的表面
    n, hx, hy, hz, rad = 92000, .80, .64, .30, .20
    q = r.normal(size=(n, 3))
    nrm = q / np.linalg.norm(q, axis=1, keepdims=True)
    face = r.random(n)
    ax = np.where(face < .62, 2, np.where(face < .80, 1, 0))
    p = r.uniform(-1, 1, (n, 3)) * [hx, hy, hz]
    for k, h in enumerate((hx, hy, hz)):
        on = ax == k
        p[on, k] = np.sign(p[on, k]) * h
    inner = np.clip(p, [-hx + rad, -hy + rad, -hz + rad * .9], [hx - rad, hy - rad, hz - rad * .9])
    d = p - inner
    nrm = d / (np.linalg.norm(d, axis=1, keepdims=True) + 1e-6)
    body = inner + nrm * [rad, rad, rad * .9]
    # 锁孔：正面挖掉一个圆和一条槽，边上亮一圈
    kx, ky = body[:, 0], body[:, 1] - .06
    hole = np.minimum(np.hypot(kx, ky) - .125, np.maximum(np.abs(kx) - .052, np.abs(ky + .17) - .15))
    front = body[:, 2] > hz - .05
    keep = ~(front & (hole < 0))
    edge = np.where(front, np.exp(-(np.maximum(hole, 0) / .018) ** 2), 0)
    body, nb, eb = body[keep], nrm[keep], edge[keep]
    # 锁梁：半圈加两条腿
    m, R, t = 36000, .47, .105
    a, b = r.uniform(0, 1, m), r.uniform(0, 2 * np.pi, m)
    arc, leg = np.pi * R, .34
    s = a * (arc + 2 * leg)
    on = (s > leg) & (s < leg + arc)
    th = np.pi - (s - leg) / R
    cx = np.where(on, R * np.cos(th), np.where(s <= leg, -R, R))
    cyy = np.where(on, leg + R * np.sin(th), np.where(s <= leg, s, arc + 2 * leg - s))
    ux, uy = np.where(on, np.cos(th), np.where(s <= leg, -1, 1)), np.where(on, np.sin(th), 0)
    ns = np.stack([ux * np.cos(b), uy * np.cos(b), np.sin(b)], 1)
    ring = np.stack([cx, cyy + hy - .04, np.zeros(m)], 1) + ns * t
    pts, nn, ed = np.vstack([body, ring]), np.vstack([nb, ns]), np.concatenate([eb, np.zeros(m)])
    rnd = r.random((len(pts), 3))
    dust = r.normal(0, 1, (2600, 3)) * [1.9, 1.1, .9]
    dw = r.random(len(dust))
    L = np.array([-.42, .62, .66])

    def frame(t):
        w = 2 * np.pi * t
        yaw, tip = -.10 + .42 * np.sin(w), .10 + .05 * np.sin(w + 1)
        q = pts + nn * (.006 * np.sin(w * 3 + rnd[:, :1] * 40))
        P, N = turn(q, yaw, tip), turn(nn, yaw, tip)
        lit = np.clip(N @ L, 0, 1)
        v = np.where(N[:, 2] > -.05, .16 + .95 * lit ** 1.5 + .55 * (1 - np.clip(N[:, 2], 0, 1)) ** 3, .05)
        y0 = -.85 + 2.55 * (.5 - .5 * np.cos(w))
        v = v * (.62 + .5 * rnd[:, 1]) + 1.15 * np.exp(-((pts[:, 1] - y0) / .035) ** 2) + ed * 1.1
        D = turn(dust, yaw * .5)
        dv = (.10 + .32 * dw) * (.5 + .5 * np.sin(w * 2 + dw * 30))
        return splat(np.vstack([P, D]), np.vstack([tint(v) * 1.75, tint(dv) * 2.4]), 316, .44)
    film('lock', FRAMES, frame, .12)


def gone():
    r = np.random.default_rng(5)
    balls = np.array([(-.86, -.20, 0, .46), (-.30, .22, .04, .62), (.38, .10, -.02, .54), (.92, -.22, 0, .42), (.05, -.20, .10, .52), (-.46, -.30, .10, .46), (.50, -.30, .10, .46)])
    P, N = [], []
    for i, (x, y, z, R) in enumerate(balls):
        n = r.normal(size=(int(90000 * R * R), 3))
        n /= np.linalg.norm(n, axis=1, keepdims=True)
        p = n * R + [x, y, z]
        ok = p[:, 1] > -.60
        for j, (a, b, c, S) in enumerate(balls):
            if j != i:
                ok &= np.linalg.norm(p - [a, b, c], axis=1) > S - .004
        P.append(p[ok])
        N.append(n[ok])
    P, N = np.vstack(P), np.vstack(N)
    k = len(P)
    rnd = r.random((k, 4))
    f = r.normal(0, 1, (6, 3)) * 2.1
    ph = r.uniform(0, 6.28, (6, 3))
    flow = np.stack([sum(np.sin(P @ f[i] + ph[i, ch] + ch * 2) for i in range(6)) for ch in range(3)], 1) / 3.2
    flow += r.normal(0, .35, (k, 3))
    L = np.array([-.40, .66, .63])

    def frame(t):
        w = 2 * np.pi * t
        yaw = .26 * np.sin(w)
        # 0–.20 停着，.20–.66 从左到右散掉，.66–.76 空着，.76–1 聚回来
        out = (t - .20) / .46 * 1.9
        lag = (P[:, 0] + 1.35) / 2.7 * .75 + rnd[:, 0] * .15
        s = np.clip(out - lag, 0, 1) if t < .76 else np.clip(1 - ((t - .76) / .24 * 1.55 - rnd[:, 1] * .55), 0, 1)
        e = s * s * (3 - 2 * s)
        far = flow * [.8, .8, .9] + ([1.1, .55, .2] if t < .76 else [-.2, -.35, .3])
        p = turn(P + far * (e ** 1.4)[:, None], yaw, .06)
        n = turn(N, yaw, .06)
        lit = np.clip(n @ L, 0, 1)
        v = np.where(n[:, 2] > -.05, .15 + .98 * lit ** 1.4 + .5 * (1 - np.clip(n[:, 2], 0, 1)) ** 3, .05) * (.62 + .5 * rnd[:, 2])
        v = v * (1 - e) ** 1.3 + .95 * np.exp(-((e - .10) / .09) ** 2) * (s > 0)
        return splat(p, tint(v) * 1.75, 345, .10)
    film('gone', FRAMES, frame, .10)


for job in sys.argv[2:] or ['plane', 'night', 'lock', 'gone']:
    {'plane': plane, 'night': night, 'lock': lock, 'gone': gone}[job]()
