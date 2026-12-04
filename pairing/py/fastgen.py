"""训练数据的整批版本（GPU / CPU 都能跑）：和 render.camera_ink + render.batch 一步一步对应，只是整批一起算，没有逐个样本的 Python 循环。
随机数的取法不同，所以和 render.batch 不是逐样本相同，但分布一样（stats() 对照两边的统计量）。"""
import math, torch, torch.nn.functional as F
import spec, render

_cache = {}
def _on(dev):
    """常量搬到设备上（只搬一次）"""
    if dev not in _cache:
        _cache[dev] = dict(BASIS=render.BASIS.to(dev), GATE2=render.GATE2.to(dev),
                           COV=render.COV.to(dev), KK=render.KK.to(dev), COV2=render.COV2.to(dev), KK2=render.KK2.to(dev))
    return _cache[dev]

def U(g, *shape): return torch.rand(*shape, generator=g, device=g.device)

def homography(B, g, sev):
    dev = g.device
    tilt = U(g, B) * math.radians(40) * sev; axis = U(g, B) * 6.283; rot = U(g, B) * 6.283
    rcam = 45 + U(g, B) * 70; f = 250 + U(g, B) * 450
    cx = render.CAM / 2 + (U(g, B) - 0.5) * 50 * sev; cy = render.CAM / 2 + (U(g, B) - 0.5) * 50 * sev
    c, s = torch.cos(rot), torch.sin(rot); z, o = torch.zeros(B, device=dev), torch.ones(B, device=dev)
    Rz = torch.stack([torch.stack([c, -s, z], -1), torch.stack([s, c, z], -1), torch.stack([z, z, o], -1)], -2)
    ux, uy = torch.cos(axis), torch.sin(axis); ct, st = torch.cos(tilt), torch.sin(tilt)
    Ru = torch.stack([torch.stack([ct + ux * ux * (1 - ct), ux * uy * (1 - ct), uy * st], -1),
                      torch.stack([uy * ux * (1 - ct), ct + uy * uy * (1 - ct), -ux * st], -1),
                      torch.stack([-uy * st, ux * st, ct], -1)], -2)
    Rm = Ru @ Rz
    Z0 = f / rcam
    K = torch.stack([torch.stack([f, z, cx], -1), torch.stack([z, f, cy], -1), torch.stack([z, z, o], -1)], -2)
    M = torch.stack([Rm[:, :, 0], Rm[:, :, 1], torch.stack([z, z, Z0], -1)], -1)
    return K @ M

def _gauss_kernels(sig, R):
    t = torch.arange(-R, R + 1, device=sig.device).float()
    k = torch.exp(-t[None] ** 2 / (2 * sig[:, None] ** 2))
    r = torch.ceil(3 * sig).clamp(min=1)                                 # 和 render.gauss_kernel 一样截在 3σ
    k = k * (t[None].abs() <= r[:, None]).float()
    return k / k.sum(1, keepdim=True)

def _grouped(im, w, pad):
    B = im.shape[0]
    return F.conv2d(im.view(1, B, *im.shape[2:]), w, padding=pad, groups=B).view(B, 1, *im.shape[2:])

def camera_ink(b, g, sev, H=None, theta=None, nframes=None, chunk=64):
    dev = g.device; C = _on(dev); B = b.shape[0]; CAM = render.CAM; AF = render.AVG_FRAMES
    D = torch.einsum('bi,ixy->bxy', b, C['BASIS'])
    M = (1 + spec.ALPHA * torch.tanh(D / spec.TAU)) * (1 + spec.BETA * C['GATE2'] * torch.exp(-(D / spec.W) ** 2))
    M = torch.round(M / spec.CODE_SCALE * 255).clamp(0, 255) / 255 * spec.CODE_SCALE
    H = H if H is not None else homography(B, g, sev)
    theta = theta if theta is not None else U(g, B) * 2 * math.pi
    vv, uu = torch.meshgrid(torch.arange(CAM, device=dev).float(), torch.arange(CAM, device=dev).float(), indexing='ij')
    q = torch.stack([uu, vv, torch.ones_like(uu)], -1).view(1, -1, 3) @ torch.linalg.inv(H).transpose(1, 2)
    xf = (q[..., 0] / q[..., 2]).view(B, CAM, CAM); yf = (q[..., 1] / q[..., 2]).view(B, CAM, CAM)
    ct, st = torch.cos(theta)[:, None, None], torch.sin(theta)[:, None, None]
    xc, yc = ct * xf - st * yf, st * xf + ct * yf
    Mc = F.grid_sample(M[:, None], torch.stack([xc / render.EXT, yc / render.EXT], -1), mode='bilinear', padding_mode='border', align_corners=False)
    J = torch.sqrt(torch.abs(torch.linalg.det(H[:, :2, :2] / H[:, 2:, 2:])))
    gscale = render.FRAD / (render.FSIZE / 2)
    # 每个样本平均 n 帧（AF/4 – AF），从随机一帧连着取
    n = torch.full((B,), nframes, device=dev) if nframes else torch.randint(max(1, AF // 4), AF + 1, (B,), generator=g, device=dev)
    f0 = torch.randint(0, render.NF, (B,), generator=g, device=dev)
    idx = (torch.arange(AF, device=dev)[None] + f0[:, None]) % render.NF                     # B × AF
    wgt = (torch.arange(AF, device=dev)[None] < n[:, None]).float() / n[:, None]            # B × AF
    small = J < render.FRAD * 0.6
    ink = torch.zeros(B, 1, CAM, CAM, device=dev)
    grid = torch.stack([xf * gscale, yf * gscale], -1)                                      # B × CAM × CAM × 2
    for sm in (False, True):
        sel = (small == sm).nonzero()[:, 0]
        cov_src, kk_src = (C['COV2'], C['KK2']) if sm else (C['COV'], C['KK'])
        for j in range(0, len(sel), chunk):
            s = sel[j:j + chunk]; m = len(s)
            cov = cov_src[idx[s]].float().div_(255).view(m * AF, 1, *cov_src.shape[1:])
            kk = kk_src[idx[s]].float().div_(255).view(m * AF, 1, *kk_src.shape[1:])
            gr = grid[s][:, None].expand(-1, AF, -1, -1, -1).reshape(m * AF, CAM, CAM, 2)
            cs = F.grid_sample(cov, gr, mode='bilinear', padding_mode='zeros', align_corners=False).view(m, AF, CAM, CAM)
            ks = F.grid_sample(kk, gr, mode='bilinear', padding_mode='zeros', align_corners=False).view(m, AF, CAM, CAM)
            v = (1 - (1 - cs.clamp(0, 0.995)) ** Mc[s]) * ks
            ink[s] = (v * wgt[s][:, :, None, None]).sum(1, keepdim=True)
    # 相机：失焦
    sig = 0.4 + U(g, B) * 0.8 + U(g, B) * 1.4 * sev
    R = int(math.ceil(3 * float(sig.max()))); k = _gauss_kernels(sig, R)
    im = _grouped(ink, k.view(B, 1, 1, -1), (0, R)); im = _grouped(im, k.view(B, 1, -1, 1), (R, 0))
    # 手抖：一条线的运动模糊（L 2–6）
    shake = U(g, B) < 0.3 * sev
    L = (2 + U(g, B) * 5).long().clamp(max=6); ang = U(g, B) * 3.1416
    LM = 6; t = torch.arange(-LM, LM + 1, device=dev).float()
    tt = t[None].expand(B, -1)
    rr = torch.round(LM + tt * torch.sin(ang)[:, None]).long(); cc = torch.round(LM + tt * torch.cos(ang)[:, None]).long()
    on = (tt.abs() <= L[:, None].float()) & shake[:, None]
    ker = torch.zeros(B, 2 * LM + 1, 2 * LM + 1, device=dev)
    bi = torch.arange(B, device=dev)[:, None].expand_as(rr)
    ker[bi[on], rr[on], cc[on]] = 1.0
    ker[~shake, LM, LM] = 1.0
    ker = ker / ker.sum((1, 2), keepdim=True)
    im = _grouped(im, ker[:, None], LM)
    # 曝光
    ins = (im > 0.01).float()
    scale = torch.where(ins.sum((1, 2, 3)) > 0, (im * ins).sum((1, 2, 3)) / ins.sum((1, 2, 3)).clamp(min=1), torch.ones(B, device=dev))
    target = 0.15 + U(g, B) * 0.45
    c = (-torch.log(1 - target) / scale.clamp(min=1e-6))[:, None, None, None]
    im = 1 - torch.exp(-c * im)
    gain = (0.6 + U(g, B) * 0.6)[:, None, None, None]; gam = (0.7 + U(g, B) * 0.7)[:, None, None, None]
    im = gain * im.clamp(0, 1) ** gam + ((U(g, B) * 0.13 - 0.05) * sev)[:, None, None, None]
    # 摩尔纹
    mo = (U(g, B) < 0.5 * sev).float(); kk2 = 0.8 + U(g, B) * 1.7; a = U(g, B) * 3.1416; amp = U(g, B) * 0.06 * mo
    im = im + amp[:, None, None, None] * torch.sin(kk2[:, None, None] * (uu[None] * torch.cos(a)[:, None, None] + vv[None] * torch.sin(a)[:, None, None]))[:, None]
    # 反光
    gl = (U(g, B) < 0.15 * sev).float()
    gx, gy = U(g, B) * CAM, U(g, B) * CAM; gr_ = 20 + U(g, B) * 50; ga = (0.3 + 0.5 * U(g, B)) * gl
    im = im * (1 - ga[:, None, None, None] * torch.exp(-((uu[None] - gx[:, None, None]) ** 2 + (vv[None] - gy[:, None, None]) ** 2) / (2 * gr_[:, None, None] ** 2))[:, None])
    # 噪点
    im = im + torch.randn(im.shape, generator=g, device=dev) * (U(g, B) * 0.06 * sev / torch.sqrt(n.float()))[:, None, None, None]
    return im.clamp(0, 1), H, D, theta

def batch(B, g, severity=1.0, bits=None, nframes=None, H=None, theta=None):
    dev = g.device
    b = bits if bits is not None else torch.randint(0, 2, (B, spec.N_CELLS), generator=g, device=dev).float() * 2 - 1
    ink, H, D, theta = camera_ink(b, g, severity, H=H, theta=theta, nframes=nframes)
    c, M = render.frame(ink)
    pol, px, py = render.polar_sample_m(ink, c, M)
    Dt, mask = render.target(px, py, H, theta, D)
    return render.normalize(pol), Dt, mask, b, ink

def stats(gen, B, g, sev):
    x, y, m, _, ink = gen(B, g, sev)
    return dict(ink_mean=float(ink.mean()), ink_std=float(ink.std()), x_std=float(x.std()), y_abs=float((y.abs() * m).sum() / m.sum()), mask=float(m.mean()))
