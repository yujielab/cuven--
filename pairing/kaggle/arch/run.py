# 网络深度对比：每块 GPU 依次从头练几个结构（固定时间预算）→ 同一套验证集 / 测试集评估 → /kaggle/working/arch
import os, sys, shutil, glob, subprocess, threading, json, time
src = os.path.dirname(glob.glob('/kaggle/input/**/look-frames.npz', recursive=True)[0])
work = '/tmp/py'; shutil.copytree(src, work, dirs_exist_ok=True)
OUT = '/kaggle/working/arch'; os.makedirs(OUT, exist_ok=True)
print(subprocess.run('nvidia-smi -L', shell=True, capture_output=True, text=True).stdout, flush=True)
env0 = dict(os.environ, CPC_FRAMES=os.path.join(work, 'look-frames.npz'), BENCH_DIR=work, E2E='0')
H = 3600
PLAN = {  # GPU: [(名字, 结构, 秒, BS, LR, 起点)]  —— 目标改成理想几何（render.TARGET = canon），从上一次的检查点接着练
    'cuda:0': [('res8x48-canon', 'res8x48', 3 * H, 128, 1e-3, 'init-res8x48.pt'), ('tiny-canon', 'tiny', 1 * H, 128, 2e-3, '')],
    'cuda:1': [('res16x64-canon', 'res16x64', 4 * H, 128, 1e-3, 'init-res16x64.pt')],
}
def lane(dev, jobs):
    for name, arch, sec, bs, lr, init in jobs:
        o = os.path.join(OUT, name)
        env = dict(env0, DEVICE=dev, ARCH=arch, BS=str(bs), LR=str(lr), TIME_BUDGET=str(sec), OUT=o, SEED='8', SEV0='0.4', TARGET='canon')
        t = time.time()
        with open(o + '.log', 'w') as f:
            r = subprocess.run([sys.executable, '-u', 'train.py', '0'] + ([init] if init else []), cwd=work, env=env, stdout=f, stderr=subprocess.STDOUT)
        ev = subprocess.run([sys.executable, '-c', f"""
import bench, json, torch
n = bench.load('{o}.pt', '{dev}')
v = bench.evaluate(n); t = bench.evaluate(n, 'test')
print(json.dumps({{'val': v, 'test': t}}))"""], cwd=work, env=env, capture_output=True, text=True)
        line = f'{name}\ttrain_rc={r.returncode}\t{(time.time() - t) / 3600:.2f}h\t{ev.stdout.strip()[-400:]}\t{ev.stderr.strip()[-300:]}'
        print(line, flush=True)
        with open(os.path.join(OUT, 'results.tsv'), 'a') as f: f.write(line + '\n')
ts = [threading.Thread(target=lane, args=(d, j)) for d, j in PLAN.items()]
[t.start() for t in ts]; [t.join() for t in ts]
print('done', flush=True)
