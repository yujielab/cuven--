"""VPS 上的调度（systemd 定时器每 20 分钟跑一次）：看 Kaggle 上 cuven-train 的状态 →
跑完了就把输出取回 ../runs-kaggle/<时间>/，比历史最好还好就更新 ../runs-kaggle/best.*，并把它作为下一次的起点上传 → 再开下一次。
额度用完、推送失败就下次再试。记录在 ../runs-kaggle/sched.log、history.tsv。"""
import os, sys, json, time, shutil, subprocess, glob
HERE = os.path.dirname(os.path.abspath(__file__))
KG = os.path.join(HERE, '..', '.venv', 'bin', 'kaggle')
OUT = os.path.join(HERE, '..', 'runs-kaggle'); os.makedirs(OUT, exist_ok=True)
ST = os.path.join(OUT, 'sched.json'); DATA = os.path.join(HERE, 'data'); KERNEL = 'yujieiceyujielab/cuven-train'
def log(*a):
    with open(os.path.join(OUT, 'sched.log'), 'a') as f: f.write(time.strftime('%F %T ') + ' '.join(str(x) for x in a) + '\n')
def kg(*args):
    r = subprocess.run([KG, *args], capture_output=True, text=True, timeout=1800); return r.returncode, (r.stdout + r.stderr).strip()
st = json.load(open(ST)) if os.path.exists(ST) else {'pushed': False, 'best': None, 'runs': 0}

def push():
    # 起点：历史最好；数据集里的代码也同步成最新的 ../py
    for f in glob.glob(os.path.join(HERE, '..', 'py', '*.py')): shutil.copy(f, DATA)
    best = os.path.join(OUT, 'best.pt')
    if os.path.exists(best): shutil.copy(best, os.path.join(DATA, 'init.pt'))
    rc, o = kg('datasets', 'version', '-p', DATA, '-m', time.strftime('auto %F %T'), '-q')
    if rc: log('dataset version failed', o[-300:]); return
    for _ in range(60):
        if kg('datasets', 'status', 'yujieiceyujielab/cuven-pairing')[1].endswith('ready'): break
        time.sleep(10)
    time.sleep(30)
    rc, o = kg('kernels', 'push', '-p', os.path.join(HERE, 'train'), '--accelerator', 'NvidiaTeslaT4')
    log('push', rc, o[-300:])
    if rc == 0 and 'error' not in o.lower(): st['pushed'] = True; st['pushed_at'] = time.time()

rc, s = kg('kernels', 'status', KERNEL)
log('status', s[-120:])
if not st['pushed']:
    push()
elif any(k in s for k in ('COMPLETE', 'ERROR', 'CANCEL')):
    d = os.path.join(OUT, time.strftime('%Y%m%d-%H%M')); os.makedirs(d, exist_ok=True)
    rc, o = kg('kernels', 'output', KERNEL, '-p', d, '-q')
    st['runs'] += 1; st['pushed'] = False
    sf = os.path.join(d, 'runs', 'state.json')
    if os.path.exists(sf):
        b = json.load(open(sf))['best']
        with open(os.path.join(OUT, 'history.tsv'), 'a') as f:
            f.write(open(os.path.join(d, 'runs', 'log.tsv')).read() if os.path.exists(os.path.join(d, 'runs', 'log.tsv')) else '')
        if st['best'] is None or b > st['best']:
            for ext in ('.pt', '.json', '.bin'): shutil.copy(os.path.join(d, 'runs', 'best' + ext), os.path.join(OUT, 'best' + ext))
            log('new best', b, 'was', st['best']); st['best'] = b
        else: log('run best', b, 'not better than', st['best'])
    else:
        log('run had no state.json', s[-200:])
    push()
json.dump(st, open(ST, 'w'))
