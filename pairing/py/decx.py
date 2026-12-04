"""解码端的实验：python3 decx.py   （用 ../bench/dhat-best.npz：验证集 + 校准集的网络输出）
  · 每个格子的可靠度（校准集上估）→ 真正的 LLR 再进 Viterbi
  · 列表 Viterbi（CRC 挑）
  · 多个窗口合起来（D̂ 直接平均 / 各自按导频对齐后把格子软值加起来）"""
import numpy as np, spec, decode

def true_rot(L, b):
    """已知真码时的旋转：格子值和真码最相关的那个"""
    return int(np.argmax(b @ L))

def norm_soft(v): return v / (np.abs(v).mean() + 1e-9)

def calibrate(Dc, Pc):
    """每个格子：按样本归一后的 y_i·b_i 的均值 μ、方差 σ² → 权重 2μ/σ²（再除以均值，只留相对大小）"""
    Y = []
    for i in range(len(Pc)):
        b = spec.cell_signs(int(Pc[i, 0]), int(Pc[i, 1]))
        for w in range(Dc.shape[1]):
            L = decode.cell_ls_all(Dc[i, w]); s = true_rot(L, b)
            Y.append(norm_soft(L[:, s]) * b)
    Y = np.array(Y)
    mu, var = Y.mean(0), Y.var(0) + 1e-6
    w = np.clip(mu, 0, None) / var
    return w / w.mean(), mu, np.sqrt(var)

# ── 列表 Viterbi：每个状态留前 LL 条；结尾回到状态 0 ──
_NS, _PREV, _O1, _O2 = decode._NS, decode._PREV, decode._O1, decode._O2
def list_viterbi(soft, LL):
    n = len(soft) // 2
    met = np.full((64, LL), -1e18); met[0, 0] = 0.0
    bp_s = np.zeros((n, 64, LL), np.int64); bp_r = np.zeros((n, 64, LL), np.int64)
    for t in range(n):
        inc = _O1 * soft[2 * t] + _O2 * soft[2 * t + 1]                                  # 64 × 2
        cand = (met[_PREV] + inc[:, :, None]).reshape(64, 2 * LL)                         # 前驱 j、名次 r → j*LL + r
        top = np.argsort(-cand, 1)[:, :LL]
        met = np.take_along_axis(cand, top, 1)
        bp_s[t] = _PREV[_NS[:, None], top // LL]; bp_r[t] = top % LL
    paths = []
    for r in range(LL):
        if met[0, r] < -1e17: break
        s, rr, bits = 0, r, []
        for t in range(n - 1, -1, -1):
            bits.append(s & 1); s, rr = bp_s[t, s, rr], bp_r[t, s, rr]
        paths.append(np.array(bits[::-1][:n - (spec.K - 1)], np.int64))
    return paths

def decode_cells(L, w=None, tries=3, LL=1):
    """L：160 × PA → 结果（或 None）。w：每个格子的权重"""
    pil = (spec.PILOTS[:, None] * L[spec.PILOT_IDX]).sum(0)
    order = np.argsort(-(pil / (np.sqrt((L[spec.PILOT_IDX] ** 2).sum(0)) + 1e-9)))
    for s in order[:tries]:
        c = norm_soft(L[:, s]) * (w if w is not None else 1.0)
        soft = spec.soft_from_cells(c)
        for bits in ([decode.viterbi(soft)] if LL == 1 else list_viterbi(soft, LL)):
            p = spec.parse_payload(bits)
            if p is not None: return p
    return None

def combine_aligned(Ls, w=None):
    """各窗口按导频定旋转、把那个旋转下的格子软值归一后加起来；结果当成只有一个旋转的 L 交给 decode_cells"""
    acc = 0
    for L in Ls:
        pil = (spec.PILOTS[:, None] * L[spec.PILOT_IDX]).sum(0)
        q = pil / (np.sqrt((L[spec.PILOT_IDX] ** 2).sum(0)) + 1e-9); s = int(np.argmax(q))
        acc = acc + max(q[s], 0) * norm_soft(L[:, s])
    return acc[:, None]

if __name__ == '__main__':
    import time
    z = np.load('../bench/dhat-best.npz')
    t0 = time.time()
    w, mu, sd = calibrate(z['Dc'], z['Pc'])
    rings = np.cumsum([0] + [n for _, n, _ in spec.RINGS])
    print('每圈的 μ/σ（校准集）：', ' '.join(f'{(mu[a:b] / sd[a:b]).mean():.2f}' for a, b in zip(rings[:-1], rings[1:])), f'{time.time() - t0:.0f}s')
    np.save('../bench/cellw.npy', w)
    for k, sev in enumerate((0.5, 0.75, 1.0)):
        D, P = z[f'D{k}'], z[f'P{k}']; n, Wn = D.shape[:2]
        Ls = [[decode.cell_ls_all(D[i, j]) for j in range(Wn)] for i in range(n)]
        truth = [(int(P[i, 0]), int(P[i, 1])) for i in range(n)]
        def rate(f):
            ok = bad = 0
            for i in range(n):
                p = f(i)
                if p is None: continue
                ok += p == truth[i]; bad += p != truth[i]
            return f'{ok / n:.1%}/{bad / n:.2%}'
        row = {
            '基线（1 窗）': rate(lambda i: decode_cells(Ls[i][0])),
            '加权（1 窗）': rate(lambda i: decode_cells(Ls[i][0], w)),
            '加权+列表4': rate(lambda i: decode_cells(Ls[i][0], w, LL=4)),
            '加权+列表16': rate(lambda i: decode_cells(Ls[i][0], w, LL=16)),
            '基线 4 窗任一': rate(lambda i: next((p for p in (decode_cells(L) for L in Ls[i]) if p == truth[i]), next((p for p in (decode_cells(L) for L in Ls[i]) if p is not None), None))),
            'D̂ 平均 2 窗+加权': rate(lambda i: decode_cells(decode.cell_ls_all(D[i, :2].mean(0)), w)),
            'D̂ 平均 4 窗+加权': rate(lambda i: decode_cells(decode.cell_ls_all(D[i].mean(0)), w)),
            '对齐合并 2 窗+加权': rate(lambda i: decode_cells(combine_aligned(Ls[i][:2]), w, tries=1)),
            '对齐合并 4 窗+加权': rate(lambda i: decode_cells(combine_aligned(Ls[i]), w, tries=1)),
            '对齐合并 4 窗+加权+列表4': rate(lambda i: decode_cells(combine_aligned(Ls[i]), w, tries=1, LL=4)),
        }
        print(f'sev {sev}（成功/误读）', ' | '.join(f'{a} {b}' for a, b in row.items()), f'{time.time() - t0:.0f}s', flush=True)
