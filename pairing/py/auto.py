"""自动迭代：一直跑。每一轮从目前最好的检查点接着练（随机挑学习率、步数、难度、种子；有几块 GPU 就同时练几个候选）→
bench.py 的验证集评估 → 比最好的好才留下（另在测试集上报一次数）。全部记在 $RUNS/log.tsv；断了重启从 $RUNS/state.json 接着来。
不动 ../model/ 下发出去的权重：觉得 best.* 可以了，再手动拷过去。
环境变量：RUNS（默认 ../runs）、INIT（起点，默认 ../model/cpc1.pt）、DEVICES（逗号分隔，如 cuda:0,cuda:1；默认 cpu）、
          TIME_LIMIT（秒，到点前不再开新一轮；默认不限）、MIN_GAIN
  python3 auto.py              （VPS 上由 systemd 的 cuven-train.service 拉起；Kaggle 上由 kaggle/train/run.py 拉起）"""
import os, sys, json, time, random, shutil, subprocess, torch
import bench

HERE = os.path.dirname(os.path.abspath(__file__))
RUNS = os.environ.get('RUNS', os.path.join(HERE, '..', 'runs'))
INIT = os.environ.get('INIT', os.path.join(HERE, '..', 'model', 'cpc1.pt'))
DEVICES = os.environ.get('DEVICES', 'cpu').split(',')
TIME_LIMIT = float(os.environ.get('TIME_LIMIT', 1e12))
STATE = os.path.join(RUNS, 'state.json')
LOG = os.path.join(RUNS, 'log.tsv')
MIN_GAIN = float(os.environ.get('MIN_GAIN', 0.002))   # 三档平均成功率至少高这么多才算更好；测试集另外核对
GPU = DEVICES[0] != 'cpu'
SPACE = ({'LR': [3e-4, 7e-4, 1.5e-3], 'STEPS': [3000, 6000], 'BS': [128, 256], 'SEV0': [0.5, 0.75], 'SEV1': [1.0]} if GPU else
         {'LR': [3e-4, 7e-4, 1.5e-3], 'STEPS': [2000, 4000], 'BS': [32], 'SEV0': [0.5, 0.75], 'SEV1': [1.0]})
if os.environ.get('STEPS_LIST'): SPACE['STEPS'] = [int(x) for x in os.environ['STEPS_LIST'].split(',')]   # 测试用
ROUND_EST = float(os.environ.get('ROUND_EST', 3600 if GPU else 7200))                    # 估一轮最长多久（离 TIME_LIMIT 不够就停）

def score(r): return sum(a for a, _ in r.values()) / len(r)
def fmt(r): return ' '.join(f'{a:.3f}/{b:.4f}' for a, b in r.values())
def log(cols):
    new = not os.path.exists(LOG)
    with open(LOG, 'a') as f:
        if new: f.write('time\tround\tdevice\tLR\tSTEPS\tBS\tSEV0\tSEV1\tval(成功/误读 ×3 档)\tval均\t结果\ttest\n')
        f.write('\t'.join(str(c) for c in cols) + '\n')

def main():
    t_start = time.time()
    torch.set_num_threads(4); os.makedirs(RUNS, exist_ok=True)
    best = os.path.join(RUNS, 'best.pt')
    if os.path.exists(STATE):
        st = json.load(open(STATE))
    else:
        shutil.copy(INIT, best)
        r = bench.evaluate(bench.load(best)); t = bench.evaluate(bench.load(best), 'test')
        st = {'round': 0, 'best': score(r)}
        log([time.strftime('%F %T'), 0, '-', '-', '-', '-', '-', '-', fmt(r), f'{score(r):.4f}', f'起点（{os.path.basename(INIT)}）', fmt(t)])
        json.dump(st, open(STATE, 'w'))
    while time.time() - t_start + ROUND_EST < TIME_LIMIT:
        st['round'] += 1; rnd = st['round']
        jobs = []
        for d, dev in enumerate(DEVICES):
            cfg = {k: random.Random(rnd * 7919 + d * 104729 + i).choice(v) for i, (k, v) in enumerate(SPACE.items())}
            cand = os.path.join(RUNS, f'cand{d}')
            env = dict(os.environ, OUT=cand, E2E='0', SEED=str(10000 + rnd * 16 + d), DEVICE=dev,
                       **{k: str(v) for k, v in cfg.items() if k != 'STEPS'})
            f = open(os.path.join(RUNS, f'train{d}.log'), 'a'); f.write(f'\n== round {rnd} {dev} {cfg} {time.strftime("%F %T")}\n'); f.flush()
            jobs.append((dev, cfg, cand, f, subprocess.Popen([sys.executable, 'train.py', str(cfg['STEPS']), best], cwd=HERE, env=env, stdout=f, stderr=subprocess.STDOUT)))
        results = []
        for dev, cfg, cand, f, p in jobs:
            p.wait(); f.close()
            if p.returncode != 0:
                log([time.strftime('%F %T'), rnd, dev, *cfg.values(), '-', '-', f'训练失败 {p.returncode}', '-']); continue
            r = bench.evaluate(bench.load(cand + '.pt')); results.append((score(r), r, dev, cfg, cand))
        if not results:
            json.dump(st, open(STATE, 'w')); time.sleep(60); continue
        results.sort(key=lambda z: -z[0])
        for k, (s, r, dev, cfg, cand) in enumerate(results):
            if k == 0 and s > st['best'] + MIN_GAIN:
                st['best'] = s
                for ext in ('.pt', '.json', '.bin'): shutil.copy(cand + ext, os.path.join(RUNS, 'best' + ext))
                shutil.copy(cand + '.pt', os.path.join(RUNS, f'best-r{rnd:04d}.pt'))
                t = bench.evaluate(bench.load(best), 'test')
                log([time.strftime('%F %T'), rnd, dev, *cfg.values(), fmt(r), f'{s:.4f}', '更好，留下', fmt(t)])
            else:
                log([time.strftime('%F %T'), rnd, dev, *cfg.values(), fmt(r), f'{s:.4f}', f'没留下（最好 {st["best"]:.4f}）', '-'])
        json.dump(st, open(STATE, 'w'))
    print('到时间了，停', flush=True)

if __name__ == '__main__':
    main()
