"""《月亮比昨晚近》：官网上每一块屏幕里放的那段原创动画。两个镜头：先远后近，接着从头放就像又切回远景，看不出缝。

  python3 www/tools/moon.py <存到哪个文件夹>                 渲全片，压成 moon-film.mp4（四个进程一起，几分钟）
  python3 www/tools/moon.py <存到哪个文件夹> wide:2.5 …       只看几帧：镜头名:第几秒（wide、near）

要 numpy、opencv-python-headless、Pillow、ffmpeg。和 scene.py 是同一片湖、同一个人：那边画静帧，这边让它动起来。
长度都按 2400×1350 的画布写，出片 2560×1440、24 帧。"""
import os, subprocess, sys
import cv2
import numpy as np
from PIL import Image, ImageDraw

OW, OH, FPS = 2560, 1440, 24
K0 = OW / 2400
F = np.float32
YY, XX = np.mgrid[0:OH, 0:OW].astype(F)
CUT = [('wide', 8), ('near', 6)]     # 先后和秒数


def col(h): return np.array([int(h[i:i + 2], 16) for i in (1, 3, 5)], F) / 255
def smooth(a, b, v): t = np.clip((v - a) / (b - a), 0, 1); return t * t * (3 - 2 * t)
def blur(a, r): return cv2.GaussianBlur(a, (0, 0), max(r, .01))
def small(a, r, d=8): return cv2.resize(blur(cv2.resize(a, (OW // d, OH // d), interpolation=cv2.INTER_AREA), r / d), (OW, OH), interpolation=cv2.INTER_CUBIC)


def fbm(w, h, cx, cy, seed, octaves=6, gain=.5):
    r = np.random.default_rng(seed); out = np.zeros((h, w), F); amp, tot = 1., 0.
    for o in range(octaves):
        g = r.random((max(2, int(cy * 2 ** o)) + 1, max(2, int(cx * 2 ** o)) + 1)).astype(F)
        out += amp * cv2.resize(g, (w, h), interpolation=cv2.INTER_CUBIC); tot += amp; amp *= gain
    return out / tot


def tile(n, lo, hi, slope, seed, squash=1.):
    """上下左右都接得上的一块噪声：只留 lo–hi 这段粗细，平均 0、起伏 1"""
    r = np.random.default_rng(seed); f = np.fft.rfft2(r.normal(size=(n, n)))
    fy = np.fft.fftfreq(n)[:, None] * n * squash; fx = np.fft.rfftfreq(n)[None] * n; q = np.hypot(fx, fy)
    f *= np.where(q > 0, np.maximum(q, .5) ** slope, 0) * smooth(lo * .5, lo, q) * (1 - smooth(hi, hi * 1.6, q))
    a = np.fft.irfft2(f, s=(n, n)); return (a / a.std()).astype(F)


def pick(tex, u, v): n = tex.shape[0]; return cv2.remap(tex, np.mod(u, n).astype(F), np.mod(v, n).astype(F), cv2.INTER_LINEAR, borderMode=cv2.BORDER_WRAP)


def ridge(seed, base, amp, rough, a=0., b=1., n=10):
    """一层山脊：a–b 是只取横着的哪一段"""
    r = np.random.default_rng(seed); v = np.zeros(OW); k_, tot = 1., 0.; xs = np.linspace(a, b, OW)
    for o in range(n):
        k = int(rough * 2 ** o) + 2; p = r.random(k + 1); q = np.interp(xs * k, np.arange(k + 1), p); v += k_ * (1 - np.abs(2 * q - 1) if o < 2 else q); tot += k_; k_ *= .46
    return base - amp * (v / tot)


# ── 风：一阵一阵的，围巾、头发、衣摆、草都听它的
def gust(t): return .62 + .24 * np.sin(2 * np.pi * .19 * t + .6) + .14 * np.sin(2 * np.pi * .43 * t + 2.1)
def flame(t): return 1 + .05 * np.sin(2 * np.pi * 2.3 * t) + .045 * np.sin(2 * np.pi * 3.7 * t + 1) + .03 * np.sin(2 * np.pi * 7.1 * t + 2) - .10 * np.exp(-((t % 3.4 - 2.2) / .09) ** 2)


# ── 天、星星、云、月亮
STOPS = [(0, '#030716'), (.22, '#07183a'), (.44, '#113c74'), (.60, '#3b78ae'), (.80, '#9ac3da')]


def sky(mx, my, mr, stretch=1.):
    y = YY / OH * stretch; img = np.zeros((OH, OW, 3), F)
    for (a, ca), (b, cb) in zip(STOPS, STOPS[1:]):
        m = (y >= a) & (y <= b); t = np.clip((y - a) / (b - a), 0, 1)[..., None]; img[m] = (col(ca) + (col(cb) - col(ca)) * t)[m]
    img[y > .8] = col('#a4cadd'); d = np.hypot(XX - mx, YY - my); e = np.maximum(d - mr, 0); s = mr / 188
    img += (np.exp(-e / (62 * s)) * .40)[..., None] * np.array([1., .90, .74], F) + (np.exp(-(d / (440 * s)) ** 1.2) * .34 + np.exp(-(d / (1050 * s)) ** 1.1) * .10)[..., None] * np.array([.62, .82, 1.], F)
    return img, d


def stars(d, mr, big=1., n=1000, low=.56):
    """分成八拨，各闪各的"""
    r = np.random.default_rng(7); out = []; h = int(OH * low)
    for g in range(8):
        a = np.zeros((h, OW), F); m = n // 8; xs, ys, v = r.uniform(2, OW - 3, m), r.random(m) ** 1.35 * (h - 6) + 2, r.random(m) ** 3 * 1.5 + .16
        for x, y, b in zip(xs, ys, v):
            i, j, u, w = int(x), int(y), x % 1, y % 1; a[j:j + 2, i:i + 2] += b * np.array([[(1 - u) * (1 - w), u * (1 - w)], [(1 - u) * w, u * w]], F)
        a = blur(a, .95 * big) * 5.2 * big * big; out.append(a * smooth(mr * .9, mr * 2.7, d[:h]) * (1 - smooth(.55, .98, YY[:h] / h)))
    return out


def twinkle(img, groups, t):
    h = groups[0].shape[0]; s = sum(g * F(.78 + .34 * np.sin(2 * np.pi * (.31 + .07 * i) * t + i * 1.9)) for i, g in enumerate(groups)); img[:h] += s[..., None] * np.array([.86, .93, 1.], F)


CLOUD = (tile(1024, 2, 200, -1.75, 11), tile(1024, 4, 300, -1.55, 12, 2.6))


def clouds(t, cy, tall, scale, speed):
    w, h = OW // 2, OH // 2; x, y = XX[::2, ::2], YY[::2, ::2]
    n = pick(CLOUD[0], x * .20 / scale + t * speed * .20, y * .40 / scale) * .62 + pick(CLOUD[1], x * .34 / scale + t * speed * .47 + 300, y * .62 / scale + 200) * .5
    return cv2.resize(smooth(.35, 2.1, n) * np.exp(-((y - cy) / tall) ** 2), (OW, OH), interpolation=cv2.INTER_CUBIC)


def moon(r):
    """月亮这一张：预乘好的 RGBA，边长 2r+8。海的边被噪声扯歪，亮面上撒几个带射线的环形山"""
    n = int(2 * r + 8); Y, X = np.mgrid[0:n, 0:n].astype(F); u, v = (X - n / 2) / r, (Y - n / 2) / r; q = np.hypot(u, v); sea = np.zeros((n, n), F)
    a, b = u + .16 * (fbm(n, n, 5, 5, 61, 6, .58) - .5), v + .16 * (fbm(n, n, 5, 5, 62, 6, .58) - .5)
    for x, y, w, k in ((-.34, -.36, .30, .9), (-.08, -.46, .22, .7), (-.46, .02, .26, .8), (-.30, .30, .24, .55), (.22, -.30, .20, .8), (.34, -.04, .24, .75), (.10, -.02, .16, .4), (.52, -.22, .12, .5)): sea += k * np.exp(-(((a - x) ** 2 + (b - y) ** 2) / w ** 2) ** 2.1)
    sea = np.clip(sea, 0, 1) * (.62 + .76 * fbm(n, n, 9, 9, 5, 6, .6)); hi = np.zeros((n, n), F); g = np.random.default_rng(17)
    for x, y, w, k in ((-.12, .66, .055, 1.), (-.24, .12, .034, .8), (-.55, -.14, .026, .7), (.30, .44, .030, .5), (.62, .22, .024, .5), (.08, .38, .020, .4)):
        dx, dy = u - x, v - y; d = np.hypot(dx, dy); th = np.arctan2(dy, dx); ray = sum(np.cos(m * th + f) for m, f in ((7, 1.), (11, 2.6), (17, 4.))) / 3; hi += k * (np.exp(-(d / w) ** 2) * .55 + np.exp(-d / (w * 4.2)) * smooth(-.1, .9, ray) * .42)
    for x, y, w in zip(g.uniform(-.8, .8, 90), g.uniform(-.8, .9, 90), g.gamma(2, .008, 90) + .006): d = np.hypot(u - x, v - y) / w; hi += .16 * np.exp(-((d - 1) / .32) ** 2) - .12 * np.exp(-(d / .8) ** 4)
    al = smooth(1 + 1.2 / r, 1 - 1.2 / r, q); lum = .955 - .30 * sea - .13 * (fbm(n, n, 14, 14, 15, 6, .62) - .5) + .10 * hi - .09 * smooth(.55, 1, q); tint = np.array([1., .955, .845], F) * (1 - sea[..., None] * .5) + np.array([.93, .945, .97], F) * sea[..., None] * .5
    return np.dstack([np.clip(lum, 0, 1)[..., None] * tint * al[..., None], al]).astype(F)


def stamp(img, spr, cx, cy, s=1., back=None, veil=.62):
    """把一张带透明的小图按中心放上去；back 是盖在它前面的云"""
    n = spr.shape[0]; w = int(n * s) + 4; x0, y0 = int(cx - w / 2), int(cy - w / 2); M = np.array([[s, 0, cx - x0 - n * s / 2], [0, s, cy - y0 - n * s / 2]], F); a = cv2.warpAffine(spr, M, (w, w), flags=cv2.INTER_AREA if s < 1 else cv2.INTER_CUBIC)
    X0, Y0, X1, Y1 = max(x0, 0), max(y0, 0), min(x0 + w, OW), min(y0 + w, OH)
    if X1 <= X0 or Y1 <= Y0: return
    a = a[Y0 - y0:Y1 - y0, X0 - x0:X1 - x0]; q = img[Y0:Y1, X0:X1]
    if back is not None: k = (1 - back[Y0:Y1, X0:X1] * veil)[..., None]; q[:] = q * (1 - a[..., 3:]) + a[..., :3] * k + a[..., 3:] * (1 - k) * np.array([.44, .56, .74], F)
    else: q[:] = q * (1 - a[..., 3:]) + a[..., :3]


# ── 山：每层一张预乘好的 RGBA
def hills(rows, mx, cut=(0., 1.), soft=0., fogh=.17):
    out = []; x = XX / OW
    for sd, b, a, rg, cc, fg in rows:
        r = ridge(sd, b, a, rg, *cut) * OH; mk = smooth(-1.1, 1.1, YY - r[None]).astype(F); g = np.pad(r, 280, mode='edge'); kk = np.exp(-(np.arange(-280, 281) / 118) ** 2); sm = np.convolve(g, kk / kk.sum(), 'valid')
        fog = smooth(-.02 * OH, fogh * OH, YY - sm[None]) * fg; body = col(cc) * (1 + .20 * (fbm(OW, OH, 30, 60, sd + 50, 4) - .5))[..., None]
        body = body * (1 - fog[..., None]) + col('#a8cbe0') * fog[..., None] * (.70 + .44 * np.exp(-((x - mx) / .24) ** 2))[..., None]; p = np.dstack([body * mk[..., None], mk]).astype(F); out.append(blur(p, soft) if soft else p)
    return out


def zoom(p, z, cx, cy, dx=0., dy=0.): return cv2.warpAffine(p, np.array([[z, 0, cx - cx * z + dx], [0, z, cy - cy * z + dy]], F), (OW, OH), flags=cv2.INTER_CUBIC, borderMode=cv2.BORDER_REPLICATE)
def over(img, p): img *= 1 - p[..., 3:]; img += p[..., :3]


# ── 水：上面那幅倒过来，按波纹的坡度挪；月光落在坡度刚好的地方，碎成一片
WAVE = (tile(1024, 3, 40, -1.0, 31, .55), tile(1024, 8, 90, -.8, 32, .5), tile(1024, 20, 220, -.7, 33, .5))


def water(img, top, mx, t, wide=1., deep=1., calm=1.):
    top = int(round(top)); h = OH - top
    if h < 4: return
    v = (np.arange(h, dtype=F)[:, None] + .5) / (OH * .215 * deep); z = 1 / (v + .055); X = (XX[top:] - mx) / OW * z; Z = np.broadcast_to(z, X.shape); step = z * z / (OH * .215 * deep)
    sx = np.zeros((h, OW), F); sy = np.zeros((h, OW), F); rough = np.zeros((h, 1), F)
    for i, (w, f, a, u) in enumerate(zip(WAVE, (170, 330, 610), (.9, .75, .6), (26, 46, 74))):
        k = np.exp(-(step * f / 1024 * (9, 22, 50)[i] * 1.1) ** 2); n1 = pick(w, X * f + t * u * .55, Z * f * .9 + t * u); n2 = pick(w, X * f * 1.13 - t * u * .62 + 411, Z * f * .97 + t * u * .73 + 97); sy += a * k * (n1 + n2) * .7; sx += a * k * (n1 - n2) * .7; rough += (a * a * (1 - k * k)).mean(1, keepdims=True)
    amp = calm * (3 + 62 * v / (v + .55)); src = img[top - 1::-1][:h]
    if src.shape[0] < h: src = np.pad(src, ((0, h - src.shape[0]), (0, 0), (0, 0)), mode='edge')
    src = cv2.GaussianBlur(src.astype(F), (0, 0), sigmaX=3, sigmaY=11)     # 水面不平，倒影上下是糊的；不糊的话山的边会碎成锯齿
    ry = np.clip(np.arange(h, dtype=F)[:, None] * 1.02 + sy * amp * .55, 0, h - 1).astype(F); rx = np.clip(XX[top:] + sx * amp * .5, 0, OW - 1).astype(F); q = np.clip(v / (1 / .215 * .22), 0, 1)
    ref = cv2.remap(src.astype(F), rx, ry, cv2.INTER_LINEAR); wat = ref * (.70 - .34 * q)[..., None] + np.array([.012, .045, .11], F) * (.4 + .8 * q)[..., None]
    wd = (.013 + .062 * v / (1 + .25 * v)) * OW * wide; g = np.exp(-((XX[top:] - mx + sx * wd * .55) / wd) ** 2); s = sy / np.sqrt(1.9); lit = smooth(.25, 1.35, s) * (1 - np.exp(-1.4 / (rough + .25))) + .50 * (1 - np.exp(-rough * 1.6)); lit = lit * 1.35
    wat += (g * lit * (1.12 - .30 * q))[..., None] * np.array([1., .93, .78], F) + (np.exp(-((XX[top:] - mx) / (wd * 3.4)) ** 2) * .11 * (1 - q))[..., None] * np.array([.8, .92, 1.], F)
    edge = np.clip(np.arange(h, dtype=F) / 2.5, 0, 1)[:, None, None]; img[top:] = img[top:] * (1 - edge) + wat * edge


# ── 前景：草坡、人、围巾、灯、狐狸。都按画布上的位置写，换个镜头只换怎么看过去
XS = np.arange(-240, 2641); HILL = .905 * 1350 - 150 * np.exp(-((XS / 2400 - .27) / .17) ** 2) - 22 * np.exp(-((XS / 2400 - .05) / .09) ** 2) + 92 * smooth(.44, .86, XS / 2400.) + 3.2 * np.sin(XS / 31) + 2.2 * np.sin(XS / 13 + 1)
def ground(x): return float(np.interp(x, XS, HILL))
FX = .285 * 2400; FY = ground(FX) + 5; GX = FX - 206; GY = ground(GX) + 6


def curve(p, n=14):
    p = [p[0], *p, p[-1]]; o = []
    for i in range(1, len(p) - 2):
        a, b, c, e = map(np.array, (p[i - 1], p[i], p[i + 1], p[i + 2]))
        for t in np.linspace(0, 1, n, endpoint=False): o.append(.5 * (2 * b + (c - a) * t + (2 * a - 5 * b + 4 * c - e) * t * t + (3 * b - a - 3 * c + e) * t ** 3))
    return np.array(o + [np.array(p[-2], float)])


def turn(p, c, deg): a = np.radians(deg); p = np.asarray(p, float) - c; return p @ np.array([[np.cos(a), np.sin(a)], [-np.sin(a), np.cos(a)]]) + c


class View:
    """从画布到画面：k 倍，挪 (ox, oy)；只在 box 这一块里画"""
    def __init__(s, k, ox, oy, box, ss=2.):
        x0, y0, x1, y1 = box; s.k, s.ss = k, ss; s.x0, s.y0 = int(max(0, np.floor(x0 * k + ox))), int(max(0, np.floor(y0 * k + oy))); s.x1, s.y1 = int(min(OW, np.ceil(x1 * k + ox))), int(min(OH, np.ceil(y1 * k + oy))); s.w, s.h = max(1, s.x1 - s.x0), max(1, s.y1 - s.y0); s.ox, s.oy = ox - s.x0, oy - s.y0
    def pt(s, p): p = np.asarray(p, float); return (p * s.k + (s.ox, s.oy)) * s.ss
    def mask(s, shapes, r):
        """几块拼成一个影子：先糊再切，接缝就圆了"""
        im = Image.new('L', (int(s.w * s.ss), int(s.h * s.ss)), 0); g = ImageDraw.Draw(im); q = s.k * s.ss
        for kind, a in shapes:
            a = s.pt(a)
            if kind == 'poly': g.polygon([tuple(p) for p in a], fill=255)
            elif kind == 'oval': g.ellipse([*a.min(0), *a.max(0)], fill=255)
            else:
                w = kind * q; g.line([tuple(p) for p in a], fill=255, width=max(1, int(round(w))), joint='curve')
                for x, y in (a[0], a[-1]): g.ellipse([x - w / 2, y - w / 2, x + w / 2, y + w / 2], fill=255)
        a = np.asarray(im, F) / 255
        if r: a = np.clip((blur(a, r * q) - .5) * r * q * .9 + .5, 0, 1)
        return a
    def down(s, a): return cv2.resize(a, (s.w, s.h), interpolation=cv2.INTER_AREA)
    def rim(s, a, dx, dy, b=0.):
        q = s.k * s.ss; sh = cv2.warpAffine(a, np.array([[1, 0, dx * q], [0, 1, dy * q]], F), a.shape[::-1], borderMode=cv2.BORDER_REPLICATE); o = s.down(np.clip(a - sh, 0, 1)); return blur(o, b * s.k) if b else o


def at(l): return np.asarray(l, float) + (FX, FY)
def ft(l): return np.asarray(l, float) + (GX, GY)


def scarf(t, base, length, lag, rise):
    """一条围巾尾巴：从脖子往后飘，浪从根上往梢上走，越到梢上摆得越开"""
    s = np.linspace(0, 1, 44); g = gust(t - .15 * s); a = 24 * s ** 1.15 * (.75 + .5 * g); ph = 2 * np.pi * (1.25 * s - 1.02 * t) + lag
    y = a * np.sin(ph) + 6 * s * np.sin(2 * np.pi * (2.7 * s - 1.9 * t) + lag * 2) + (1 - g) * 62 * s ** 1.6 - rise * s; x = -length * (s * (.90 + .10 * g)) + 5 * s * np.cos(ph)
    return np.stack([base[0] + x, base[1] + y], 1), .5 + .5 * np.cos(ph + .7)


def figure(v, t, look=0.):
    g = gust(t); q = lambda p: np.array([(x - (7 * g - 3) * smooth(-240, -80, y) + 2.4 * smooth(-200, -80, y) * np.sin(2 * np.pi * .8 * t + x * .05), y + (1.1 * np.sin(2 * np.pi * .27 * t) if y < -230 else 0)) for x, y in p])
    lift = 1.1 * np.sin(2 * np.pi * .27 * t); neck = np.array([4, -366]); hd = lambda p: turn(p, neck, look); hair = lambda p: hd(np.array([(x + (4 * np.sin(2 * np.pi * .9 * t + y * .05) - 9 * (g - .6)) * smooth(-20, -78, x), y + 3 * np.sin(2 * np.pi * .7 * t + x * .06) * smooth(-30, -78, x)) for x, y in p]))
    arm = 1.8 * np.sin(2 * np.pi * .31 * t + 1)
    body = [('poly', at(curve(q([(-34, -352), (-52, -322), (-55, -262), (-58, -200), (-84, -116), (-100, -80), (-58, -72), (-18, -80), (20, -72), (56, -78), (50, -140), (44, -208), (46, -268), (56, -318), (36, -352), (0, -362)])))),
            ('oval', at(hd([(-29, -430), (31, -362)]) + (0, lift))), ('poly', at(curve(hair([(-26, -424), (-44, -396), (-62, -366), (-80, -350), (-54, -355), (-62, -338), (-34, -352), (-10, -350), (8, -372), (4, -420)])) + (0, lift))),
            (20, at(curve([(40, -332), (66, -298 + arm * .4), (94, -276 + arm), (122, -288 + arm)]))), ('oval', at([(115, -298 + arm), (134, -279 + arm)])),
            (17, at([(-24, -84), (-26, -10)])), (17, at([(17, -84), (20, -10)])), ('poly', at([(-36, -30), (-17, -30), (-13, -10), (-6, 3), (-36, 3)])), ('poly', at([(10, -30), (29, -30), (33, -11), (45, -5), (45, 3), (10, 3)]))]
    tl = 5 * np.sin(2 * np.pi * .23 * t) + 3 * np.sin(2 * np.pi * .61 * t + 1); root = np.array([-22, -20]); tail = [(-22, -20), (-50, -18), (-72, -32), (-82, -58), (-80, -92), (-102, -70), (-110, -38), (-96, -8), (-60, 4), (-20, 2), (-22, -20)]; tail = [turn(np.array([p]), root, tl * smooth(10, 95, np.hypot(*(np.array(p) - root))))[0] for p in tail]
    up = -9 * smooth(2.6, 3.8, t) + 1.2 * np.sin(2 * np.pi * .2 * t); jaw = np.array([28, -92]); fh = lambda p: ft(turn(p, jaw, up)); ear = 13 * np.exp(-((t % 4.3 - 1.7) / .07) ** 2) - 9 * np.exp(-((t % 4.3 - 1.88) / .07) ** 2)
    fox = [('poly', ft(curve([(26, -92), (6, -86), (-16, -66), (-32, -36), (-34, -8), (-20, 0), (34, 0), (44, -4), (40, -30), (42, -62), (38, -84), (26, -92)]))), ('oval', fh([(12, -124), (56, -84)])), ('poly', fh([(44, -114), (76, -97), (74, -91), (46, -88)])), ('poly', fh(turn([(14, -112), (16, -148), (33, -121)], np.array([24, -114]), ear))), ('poly', fh([(33, -121), (46, -148), (51, -112)])), ('poly', ft(curve(tail)))]
    tails = [scarf(t, (4, -352 + lift), 214, 0., 6), scarf(t, (0, -345 + lift), 146, 2.2, -14)]; ribs = []; fold = Image.new('L', (int(v.w * v.ss), int(v.h * v.ss)), 150); gd = ImageDraw.Draw(fold)
    for (c, sh), (w0, w1) in zip(tails, ((25, 4.5), (19, 4))):
        n = np.stack([-np.gradient(c[:, 1]), np.gradient(c[:, 0])], 1); n /= np.linalg.norm(n, axis=1, keepdims=True) + 1e-6; w = (np.linspace(w0, w1, len(c)) * (.80 + .20 * sh) / 2)[:, None]; A, B = at(c + n * w), at(c - n * w); ribs.append(('poly', np.vstack([A, B[::-1]]))); pa, pb = v.pt(at(c + n * w * 1.6)), v.pt(at(c - n * w * 1.6))
        for i in range(len(c) - 1): gd.polygon([tuple(pa[i]), tuple(pa[i + 1]), tuple(pb[i + 1]), tuple(pb[i])], fill=int(70 + 185 * sh[i]))
    ribs = [[ribs[1]], [ribs[0]]]; ribs[1].append(('poly', at(curve(hd([(-27, -370), (2, -362), (30, -372), (35, -350), (4, -338), (-30, -346), (-27, -370)])) + (0, lift))))
    hand = at([(124.5, -286 + arm)])[0]; sw = 3.4 * np.sin(2 * np.pi * .44 * t) + 1.3 * np.sin(2 * np.pi * .97 * t + 1) + 3 * (g - .5); lamp = hand + turn(np.array([[0., 50.]]), np.zeros(2), sw)[0]
    return body, fox, ribs, v.down(blur(np.asarray(fold, F) / 255, 1.6 * v.k * v.ss)), hand, lamp, sw


def blades(v, seed, n, tall=1.):
    """草：一根一根画；另外记下每个点离地多高，风来了越高的弯得越多"""
    im = Image.new('L', (int(v.w * v.ss), int(v.h * v.ss)), 0); g = ImageDraw.Draw(im); r = np.random.default_rng(seed); xa, xb = -v.ox / v.k - 30, (v.w - v.ox) / v.k + 30
    for px in r.uniform(xa, xb, n):
        h = r.gamma(3.2, 5.2) * (1 + .5 * (abs(px - FX) > 330)) * tall; ln = r.normal(-5, 6) * tall; y0 = ground(px) + r.uniform(-2, 16); w = r.uniform(1.3, 3.0)
        g.polygon([tuple(p) for p in v.pt([(px - w, y0 + 6), (px + ln * .28 - w * .7, y0 - h * .36), (px + ln * .62 - w * .36, y0 - h * .72), (px + ln * 1.15, y0 - h), (px + ln * .62 + w * .42, y0 - h * .72), (px + ln * .28 + w * .8, y0 - h * .36), (px + w, y0 + 6)])], fill=255)
    xs = np.linspace(xa, xb, 900); g.polygon([tuple(p) for p in v.pt([(xa, 1500), *[(x, ground(x)) for x in xs], (xb, 1500)])], fill=255); return np.asarray(im, F) / 255


FLY = np.random.default_rng(5)
FLIES = [(FLY.normal(FX + 90, 270), FLY.uniform(FY - 260, FY - 4), FLY.uniform(.4, 1), FLY.uniform(0, 6.3), FLY.uniform(.10, .22), FLY.uniform(18, 46)) for _ in range(20)]


class Front:
    """前景这一层：静的（草）先算好，动的每帧画"""
    def __init__(s, k, ox, oy, n=6200, ss=2., tall=1., near=1.):
        s.view = View(k, ox, oy, (-400, 560 if k < 1.5 else 300, 2900, 1500), ss); v = s.view; G = blades(v, 21, n, tall); s.grass = v.down(G); Y, X = np.mgrid[v.y0:v.y1, v.x0:v.x1].astype(F); s.k, s.ox, s.oy = k, ox, oy
        wx = (X - ox) / k; wy = (Y - oy) / k; gy = np.interp(wx[0], XS, HILL).astype(F)[None]; s.high = np.clip((gy + 4 - wy) / 46, 0, 1.6) ** 1.25; s.wx, s.wy = wx, wy
        lx, ly = FX + 126, FY - 236; moon_ = np.exp(-((wx / 2400 - .665) / .4) ** 2) if k < 1.5 else .55 + .45 * smooth(700, 1500, wx); s.cold = (v.rim(G, -1, 2) * (.12 + .38 * moon_) * near)[..., None] * np.array([.55, .76, 1.], F) + col('#04091a') * s.grass[..., None]
        s.warm = (s.grass * np.exp(-(np.hypot(wx - lx, (wy - FY) * 2.1) / 250) ** 1.3) * (.10 + .62 * v.rim(G, 0, 3, 1)))[..., None] * np.array([1., .62, .24], F); s.sheet = np.dstack([s.cold, s.grass]).astype(F)
    def draw(s, img, t, z=1., cx=0., cy=0., dx=0., dy=0., look=0., soft=0.):
        k, ox, oy = s.k * z, (s.ox - cx) * z + cx + dx, (s.oy - cy) * z + cy + dy; v = s.view; fl = float(flame(t)); g = gust(t)
        # 草：放大和被风吹弯，一次取样做完
        X, Y = np.meshgrid(np.arange(OW, dtype=F), np.arange(v.y0, OH, dtype=F)); u = (X - cx - dx) / z + cx - v.x0; w = (Y - cy - dy) / z + cy - v.y0; hi = cv2.remap(s.high, u, w, cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE)
        px = (X - ox) / k; bend = hi * s.k * (3.2 * g + 4.6 * g * np.sin(2 * np.pi * (px / 520 + .55 * t)) + 2.0 * np.sin(2 * np.pi * (px / 171 + .93 * t) + 1)); u2 = (u + bend).astype(F); sheet = cv2.remap(s.sheet, u2, w, cv2.INTER_CUBIC, borderMode=cv2.BORDER_REPLICATE); warm = cv2.remap(s.warm.astype(F), u2, w, cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE)
        # 人、狐狸、围巾、灯
        b = View(k, ox, oy, (FX - 345, FY - 470, FX + 215, FY + 30), v.ss); body, fox, ribs, fold, hand, lamp, sw = figure(b, t, look); S1, S2 = b.mask(ribs[0], 1.1), b.mask(ribs[1], 1.4); SC = np.maximum(S1, S2); A = np.maximum(np.maximum(b.mask(body, 1.7), b.mask(fox, 1.7)), SC); a, sc = b.down(A), b.down(SC); cross = b.down(np.clip(blur(S2, 5 * k * v.ss) * 1.5, 0, 1) * (1 - S2) * S1); Yb, Xb = np.mgrid[b.y0:b.y1, b.x0:b.x1].astype(F); wx, wy = (Xb - ox) / k, (Yb - oy) / k; dl = np.hypot(wx - lamp[0], wy - lamp[1]); hot = np.exp(-(dl / 120) ** 1.1) * fl
        rgb = np.zeros((b.h, b.w, 3), F) + col('#040917'); rgb = rgb * (1 - sc[..., None]) + sc[..., None] * (col('#c4161d') * ((.20 + .62 * fold) * (1 - .55 * cross))[..., None]); rgb += (b.rim(S2, -1.6, 1.2) * sc * .30)[..., None] * np.array([1., .62, .55], F); rgb += (b.rim(A, -2.5, 1.5) * .62 + b.rim(A, -7, 4, 3) * .12)[..., None] * np.array([.70, .87, 1.], F) * a[..., None]; rgb += (b.rim(A, -4, 0, 1) * hot * 1.2 + a * np.exp(-(dl / 80) ** 1.5) * .22 * fl)[..., None] * np.array([1., .60, .24], F)
        box = lambda x0, y0, x1, y1: ('poly', turn([(x0, y0), (x1, y0), (x1, y1), (x0, y1)], np.zeros(2), sw) + lamp); fr = b.down(b.mask([box(-17, -29, 17, -21), box(-19, 22, 19, 30), box(-16, -24, -12.5, 26), box(12.5, -24, 16, 26), box(-1.6, -52, 1.6, -28)], .8)); gl = b.down(b.mask([box(-13, -22, 13, 23)], .8))
        core = np.exp(-(((wx - lamp[0]) / 7) ** 2 + ((wy - lamp[1] - 2) / (13 * fl ** 2)) ** 2)); glass = np.array([1., .68, .27], F) * (.88 * fl) + core[..., None] * np.array([.4, .5, .55], F); rgb = rgb * (1 - gl[..., None]) + glass * gl[..., None]; rgb = rgb * (1 - fr[..., None]) + col('#150b05') * fr[..., None]; al = np.maximum(a, np.maximum(fr, gl)); q = img[b.y0:b.y1, b.x0:b.x1]; q *= 1 - al[..., None]; q += np.clip(rgb, 0, 1.2) * al[..., None]
        # 草压在脚前面
        q = img[v.y0:OH]; q *= 1 - sheet[..., 3:]; q += sheet[..., :3] + warm * fl
        # 灯的光晕、萤火虫
        lx, ly = lamp[0] * k + ox, lamp[1] * k + oy; d = np.hypot(XX[::4, ::4] - lx, YY[::4, ::4] - ly) / k; halo = cv2.resize(((np.exp(-(d / 64) ** 1.05) * .60 + np.exp(-(d / 230) ** 1.1) * .20) * fl).astype(F), (OW, OH), interpolation=cv2.INTER_CUBIC); glow(img, halo, (1., .66, .28))
        fire = np.zeros((OH, OW), F)
        for x, y, br, ph, sp, r in FLIES:
            wx_, wy_ = x + r * np.sin(2 * np.pi * sp * t + ph) + .4 * r * np.sin(2 * np.pi * sp * 2.3 * t + ph * 2), y + .55 * r * np.sin(2 * np.pi * sp * 1.4 * t + ph * 1.7); on = smooth(-.15, .8, np.sin(2 * np.pi * (sp * 1.9) * t + ph * 3)); dot(fire, wx_ * k + ox, wy_ * k + oy, br * on, 2.5 * k, 13 * k)
        glow(img, fire, (1., .80, .42))


def dot(a, x, y, b, r, R):
    m = int(R * 5); x0, x1, y0, y1 = max(0, int(x) - m), min(OW, int(x) + m), max(0, int(y) - m), min(OH, int(y) + m)
    if b > .01 and x1 > x0 and y1 > y0: q = np.hypot(XX[y0:y1, x0:x1] - x, YY[y0:y1, x0:x1] - y); a[y0:y1, x0:x1] += b * (np.exp(-(q / r) ** 2) + .22 * np.exp(-(q / R) ** 1.4))
def glow(img, a, c): k = 1 - np.clip(a, 0, 1)[..., None] * (np.array(c, F) * .94); np.subtract(1, img, out=img); img *= k; np.subtract(1, img, out=img)


def finish(img, n, vig=.34):
    """亮处晕开一点、对比拉一点、四角压一点；最后一丝颗粒，免得天上出一道一道的"""
    img = np.clip(img, 0, 1.25); b = np.clip(small(img, 30) - .42, 0, 1); img = 1 - (1 - np.clip(img, 0, 1)) * (1 - b * .46); img = np.clip(img, 0, 1); img = img * img * (3 - 2 * img) * .42 + img * .58; img *= (1 - vig * smooth(.55, 1.08, np.hypot((XX / OW - .5) * 1.02, (YY / OH - .5) * .92) * 1.42))[..., None]
    l = img.mean(-1, keepdims=True); img = l + (img - l) * 1.10; r = np.random.default_rng(1000 + n); img += (r.random((OH, OW, 1), F) + r.random((OH, OW, 1), F) - 1) * (1.5 / 255); return (np.clip(img, 0, 1) * 255 + .5).astype(np.uint8)


class Wide:
    """远景：整片湖。镜头慢慢往前推，山一层一层错开"""
    def __init__(s):
        s.mx, s.my, s.mr = .665 * OW, .345 * OH, 176 * K0; s.sky, d = sky(s.mx, s.my, s.mr); s.stars = stars(d, s.mr); s.near = .22 + 1.15 * np.exp(-(d / (430 * K0)) ** 1.3); s.moon = moon(s.mr * 1.2); s.hills = hills([(41, .70, .30, 5, '#6294bd', .9), (48, .735, .27, 5, '#3c6a99', .84), (23, .765, .21, 5, '#1d4775', .78), (36, .80, .17, 6, '#0d2647', .6)], .665); s.front = Front(K0, 0, 0)
    def frame(s, t):
        p = t / 8; img = s.sky.copy(); twinkle(img, s.stars, t); c = clouds(t, .37 * OH, .17 * OH, 1., 26); img *= 1 - (c * np.minimum(1, s.near * 1.1))[..., None] * .42; img += (c * s.near)[..., None] * np.array([.58, .76, 1.], F) * .60; stamp(img, s.moon, s.mx, s.my, (1 + .035 * p) / 1.2, c, .34)
        cx, cy = .46 * OW, .66 * OH
        for h, w in zip(s.hills, (.16, .26, .40, .56)): over(img, zoom(h, 1 + .075 * p * w, cx, cy, -10 * p * w))
        z = 1 + .075 * p * .56; top = cy + (.795 * OH - cy) * z; f = np.exp(-((YY - top + .030 * OH) / (.034 * OH)) ** 2) * np.clip(.52 + .30 * cv2.resize(pick(CLOUD[0], XX[::4, ::4] * .22 + t * 9, YY[::4, ::4] * .7 + 90), (OW, OH), interpolation=cv2.INTER_CUBIC), 0, 1); img *= 1 - .52 * f[..., None]; img += .52 * f[..., None] * np.array([.66, .82, .92], F)
        water(img, top, s.mx - 5 * p, t); s.front.draw(img, t, 1 + .075 * p, cx, cy, -10 * p, 0, look=-2.5 * smooth(1, 5, t)); return img


class Near:
    """近景：长焦，月亮一下子大了。人仰起头"""
    def __init__(s):
        s.mx, s.my, s.mr = .715 * OW, .395 * OH, 486; s.sky, d = sky(s.mx, s.my, s.mr * .62, .94); s.stars = stars(d, s.mr, 1.35, 520, .62); s.near = .30 + 1.0 * np.exp(-(d / 1050) ** 1.5); s.moon = moon(s.mr * 1.12); s.hills = hills([(48, .86, .34, 3, '#4f82b0', .92), (23, .90, .26, 3, '#295886', .86), (36, .93, .18, 3, '#12315a', .7)], .715, (.30, .78), 5., .20); s.front = Front(2.5, -852, -1366, 9000, 1.5, 1., 1.1)
    def frame(s, t):
        p = t / 6; img = s.sky.copy(); twinkle(img, s.stars, t + 3); c = clouds(t + 31, .50 * OH, .20 * OH, 2.3, 46); img *= 1 - (c * np.minimum(1, s.near * 1.1))[..., None] * .40; img += (c * s.near)[..., None] * np.array([.62, .78, 1.], F) * .50; stamp(img, s.moon, s.mx + 8 * p, s.my - 20 * p, (1 + .045 * p) / 1.12, c, .46)
        cx, cy = .42 * OW, .62 * OH
        for h, w in zip(s.hills, (.20, .34, .50)): over(img, zoom(h, 1 + .05 * p * w, cx, cy, -26 * p * w))
        top = .905 * OH; water(img, top, s.mx, t, 2.2, .7, 1.2); s.front.draw(img, t + 1.4, 1 + .05 * p, cx, cy, -26 * p, 0, look=-3 - 5 * smooth(.6, 3.4, t)); return img


def shot(name): return {'wide': Wide, 'near': Near}[name]()


def main():
    out = sys.argv[1].rstrip('/'); os.makedirs(out, exist_ok=True); looks = [a for a in sys.argv[2:] if ':' in a]; cv2.setNumThreads(4 if looks else 1)
    if looks:
        made = {}
        for a in looks:
            n, t = a.split(':'); s = made.setdefault(n, None) or shot(n); made[n] = s; Image.fromarray(finish(s.frame(float(t)), int(float(t) * FPS))).save(f'{out}/{n}-{t}.png'); print(n, t, flush=True)
        return
    if len(sys.argv) > 3 and sys.argv[2] == 'part':     # 子进程：渲第 a 到 b 帧，直接送进 ffmpeg，存成一小段
        a, b, i = map(int, sys.argv[3:6]); f = subprocess.Popen(['ffmpeg', '-v', 'error', '-y', '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-s', f'{OW}x{OH}', '-r', str(FPS), '-i', '-', '-c:v', 'libx264', '-crf', '6', '-preset', 'veryfast', '-pix_fmt', 'yuv444p', f'{out}/part-{i}.mkv'], stdin=subprocess.PIPE); at_, cur, s = 0, None, None
        for n, sec in CUT:
            for j in range(sec * FPS):
                if a <= at_ < b:
                    if cur != n: s, cur = shot(n), n
                    f.stdin.write(finish(s.frame(j / FPS), at_).tobytes())
                at_ += 1
        f.stdin.close(); sys.exit(f.wait())
    total = sum(s for _, s in CUT) * FPS; m = 4; e = [round(i * total / m) for i in range(m + 1)]; ps = [subprocess.Popen([sys.executable, __file__, out, 'part', str(e[i]), str(e[i + 1]), str(i)]) for i in range(m)]; assert not any([p.wait() for p in ps]), '有一段没渲完'
    open(f'{out}/parts.txt', 'w').write(''.join(f"file 'part-{i}.mkv'\n" for i in range(m)))
    subprocess.run(['ffmpeg', '-v', 'error', '-y', '-f', 'concat', '-i', f'{out}/parts.txt', '-vf', 'scale=out_color_matrix=bt709:out_range=tv,format=yuv420p', '-c:v', 'libx264', '-crf', '14', '-preset', 'slow', '-color_primaries', 'bt709', '-color_trc', 'bt709', '-colorspace', 'bt709', '-movflags', '+faststart', '-an', f'{out}/moon-film.mp4'], check=True); print('好了', f'{out}/moon-film.mp4')


if __name__ == '__main__': main()
