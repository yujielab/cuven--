"""训练：python3 train.py [步数] [接着练的检查点]。每 200 步存一次、打印一次；最后跑端到端解码率（单帧 / 平均 AVG_FRAMES 帧）
环境变量：ARCH（model.ARCHS 里的名字，默认 tiny；接着练时以检查点为准）、DEVICE（cuda / cuda:1：用 fastgen 整批在 GPU 上生成数据，
          自动开半精度）、BS、LR、SEED、SEV0 / SEV1、OUT、E2E=0（跳过最后的端到端）、
          TIME_BUDGET（秒；步数给 0 时先试跑几步量速度，按这个时间定步数）"""
import os, sys, time, math, copy, torch, numpy as np
import spec, render, model, decode, fastgen

torch.set_num_threads(4)
steps = int(sys.argv[1]) if len(sys.argv) > 1 else 3000
init = sys.argv[2] if len(sys.argv) > 2 else ''
DEV = os.environ.get('DEVICE', 'cpu')
GEN = fastgen.batch if DEV != 'cpu' or os.environ.get('GEN') == 'fast' else render.batch
AMP = DEV.startswith('cuda') and os.environ.get('AMP', '1') == '1'
BS = int(os.environ.get('BS', 32))
OUT = os.environ.get('OUT', '../model/cpc1')                      # 存到哪（不带扩展名）
if init:
    net, ARCH = model.load(init); print('接着训练：', init, ARCH, flush=True)
else:
    ARCH = os.environ.get('ARCH', 'tiny'); net = model.build(ARCH); print('从头练：', ARCH, flush=True)
net.to(DEV)
g = torch.Generator(device=DEV).manual_seed(int(os.environ.get('SEED', 1234)))  # 接着练时换个种子，不然重放同一批数据
torch.backends.cudnn.benchmark = True

def step_fn(net, opt, scaler, sev):
    x, y, m, _, _ = GEN(BS, g, severity=sev)
    with torch.autocast('cuda', dtype=torch.float16, enabled=AMP):
        out = net(model.with_radius(x))
    loss = (((out.float() - y) ** 2) * m).sum() / m.sum()
    opt.zero_grad(set_to_none=True); scaler.scale(loss).backward(); scaler.step(opt); scaler.update()
    return out, y, m, loss

if steps == 0:                                                       # 按时间定步数：拿一份拷贝试跑
    tn = copy.deepcopy(net); to = torch.optim.Adam(tn.parameters(), 1e-4); ts = torch.amp.GradScaler(enabled=AMP)
    for i in range(25):
        if i == 5:
            if DEV.startswith('cuda'): torch.cuda.synchronize(DEV)
            t = time.time()
        step_fn(tn, to, ts, 1.0)
    if DEV.startswith('cuda'): torch.cuda.synchronize(DEV)
    per = (time.time() - t) / 20
    steps = max(200, int(float(os.environ['TIME_BUDGET']) / (per * 1.08)))
    print(f'每步 {per * 1000:.0f} ms → {steps} 步', flush=True); del tn, to

LR = float(os.environ.get('LR', 2e-3))                             # 最大学习率
opt = torch.optim.Adam(net.parameters(), lr=LR)
sched = torch.optim.lr_scheduler.OneCycleLR(opt, max_lr=LR, total_steps=steps, pct_start=0.08)
scaler = torch.amp.GradScaler(enabled=AMP)
t0 = time.time(); run = 0.0
for step in range(1, steps + 1):
    sev0 = float(os.environ.get('SEV0', 0.75 if init else 0.4))
    sev = min(float(os.environ.get('SEV1', 1.0)), sev0 + step / (steps * 0.5))   # 先易后难（接着训练时默认从 0.75 起；SEV0 / SEV1 改起止）
    net.train()
    out, y, m, loss = step_fn(net, opt, scaler, sev); sched.step()
    run = 0.98 * run + 0.02 * float(loss.detach()) if step > 1 else float(loss.detach())
    if step % 200 == 0 or step == steps:
        # 格子正负的准确率（匹配滤波 + 已知旋转之外的那套，直接看取样点的正负）
        with torch.no_grad():
            acc = (((out > 0) == (y > 0)).float() * m).sum() / m.sum()
        print(f'step {step} loss {run:.4f} sign-acc {float(acc):.3f} sev {sev:.2f} {time.time() - t0:.0f}s', flush=True)
        if ARCH == 'tiny': torch.save({k: v.cpu() for k, v in net.state_dict().items()}, OUT + '.pt')   # 老格式，和以前的工具兼容
        else: model.save(net, ARCH, OUT + '.pt')
net.cpu().eval()
(model.export if ARCH == 'tiny' else model.export_res)(net, OUT + '.json', OUT + '.bin')
if os.environ.get('E2E', '1') == '0': sys.exit(0)                  # 自动迭代时跳过（bench.py 另外评估）

# 端到端：随机配对码 → 渲染 → 解码
def e2e(n, sev, seed, nf):
    g2 = torch.Generator().manual_seed(seed); rng = np.random.default_rng(seed)
    ok = 0
    for i in range(n):
        pid, sec = int(rng.integers(0, 1 << 24)), int(rng.integers(0, 1 << 32))
        b = torch.tensor(spec.cell_signs(pid, sec), dtype=torch.float32)[None]
        x, _, _, _, _ = render.batch(1, g2, severity=sev, bits=b, nframes=nf)
        with torch.no_grad(): d = net(model.with_radius(x))[0, 0].numpy()
        p, _, _ = decode.decode_ls(d)
        ok += int(p == (pid, sec))
    return ok / n
for sev in (0.5, 0.75, 1.0):
    print(f'e2e sev {sev}: 1 帧 {e2e(60, sev, 99 + int(sev * 10), 1):.2%} / {render.AVG_FRAMES} 帧平均 {e2e(60, sev, 99 + int(sev * 10), render.AVG_FRAMES):.2%}', flush=True)
