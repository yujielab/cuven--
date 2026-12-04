"""固定评估集（存网络的输入，任何检查点都能拿来比）
  python3 bench.py build [每档个数]        → ../bench/val.npz（挑模型用）、../bench/test.npz（报数用，不参与挑选）
  python3 bench.py eval [模型 .pt]         → 每档的解码成功率 / 误读率
每个码：同一个相机姿态，连着 W 个互不重叠的 AVG_FRAMES 帧窗口（手上有一点转动），存每个窗口归一后的极坐标图。"""
import os, sys, time, math, numpy as np, torch
import spec, render, model, decode

SEVS = (0.5, 0.75, 1.0)
W = 4                                   # 每个码连着几个窗口（16 帧一个，30 帧每秒约 2 秒）
TWIST = 0.02                            # 窗口之间手转的角度（弧度，标准差）
DIR = os.environ.get('BENCH_DIR', os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'bench'))

def make(n, sev, seed):
    g = torch.Generator().manual_seed(seed); rng = np.random.default_rng(seed)
    X = np.zeros((n, W, render.PR, render.PA), np.float16); P = np.zeros((n, 2), np.int64)
    for i in range(n):
        pid, sec = int(rng.integers(0, 1 << 24)), int(rng.integers(0, 1 << 32))
        b = torch.tensor(spec.cell_signs(pid, sec), dtype=torch.float32)[None].expand(W, -1)
        H = render.homography(1, g, sev).expand(W, -1, -1)
        th = float(torch.rand(1, generator=g)) * 2 * math.pi + torch.cumsum(torch.randn(W, generator=g) * TWIST, 0)
        x, _, _, _, _ = render.batch(W, g, severity=sev, bits=b, nframes=render.AVG_FRAMES, H=H, theta=th)
        X[i] = x[:, 0].numpy(); P[i] = pid, sec
    return X, P

def build(n):
    torch.set_num_threads(4); os.makedirs(DIR, exist_ok=True)
    for name, nn_, base in (('val', n, 1000), ('test', n // 2, 2000)):
        out = {}
        for k, sev in enumerate(SEVS):
            out[f'X{k}'], out[f'P{k}'] = make(nn_, sev, base + k)
        np.savez_compressed(os.path.join(DIR, name + '.npz'), **out)
        print('saved', name, flush=True)

def outputs(net, X, bs=256):
    """X：N × PR × PA（float16）→ 网络输出 D̂（网络在哪个设备上就在哪算）"""
    out = []; dev = next(net.parameters()).device
    with torch.no_grad():
        for i in range(0, len(X), bs):
            x = torch.from_numpy(X[i:i + bs].astype(np.float32))[:, None].to(dev)
            out.append(net(model.with_radius(x))[:, 0].float().cpu().numpy())
    return np.concatenate(out)

def evaluate(net, name='val', windows=W):
    """每档：把每个窗口单独解码 → (成功率, 误读率)。误读 = CRC 过了但不是这个码"""
    z = np.load(os.path.join(DIR, name + '.npz')); res = {}
    for k, sev in enumerate(SEVS):
        X, P = z[f'X{k}'][:, :windows], z[f'P{k}']
        n = X.shape[0]
        D = outputs(net, X.reshape(-1, render.PR, render.PA)).reshape(n, windows, render.PR, render.PA)
        ok = bad = 0
        for i in range(n):
            for w in range(windows):
                p = decode.decode_ls(D[i, w])[0]
                if p is None: continue
                if p == (int(P[i, 0]), int(P[i, 1])): ok += 1
                else: bad += 1
        res[sev] = (ok / (n * windows), bad / (n * windows))
    return res

def load(path, device=None):
    """任何结构的检查点；device 不给时有 GPU 就用 GPU"""
    net, _ = model.load(path)
    dev = device or ('cuda' if torch.cuda.is_available() else 'cpu')
    return net.to(dev).eval()

if __name__ == '__main__':
    if sys.argv[1] == 'build':
        build(int(sys.argv[2]) if len(sys.argv) > 2 else 400)
    elif sys.argv[1] == 'eval':
        torch.set_num_threads(4); t0 = time.time()
        r = evaluate(load(sys.argv[2] if len(sys.argv) > 2 else '../model/cpc1.pt'), sys.argv[3] if len(sys.argv) > 3 else 'val')
        print(' '.join(f'sev {s}: {a:.1%} (误读 {b:.2%})' for s, (a, b) in r.items()), f'{time.time() - t0:.0f}s')
