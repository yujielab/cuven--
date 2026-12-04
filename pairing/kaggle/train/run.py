# Kaggle 上的训练任务：数据集 cuven-pairing（代码、背景帧、评估集、起点 init.pt）→ 两块 T4 上跑 auto.py 约 11 小时 → /kaggle/working/runs
import os, sys, shutil, glob, subprocess
src = os.path.dirname(glob.glob('/kaggle/input/**/look-frames.npz', recursive=True)[0])
work = '/tmp/py'; shutil.copytree(src, work, dirs_exist_ok=True)              # 不放 /kaggle/working，免得输出里带上 100 MB 的数据
print(subprocess.run('nvidia-smi -L', shell=True, capture_output=True, text=True).stdout, flush=True)
env = dict(os.environ, CPC_FRAMES=os.path.join(work, 'look-frames.npz'), BENCH_DIR=work, RUNS='/kaggle/working/runs',
           INIT=os.path.join(work, 'init.pt'), DEVICES='cuda:0,cuda:1', TIME_LIMIT=str(11 * 3600))
r = subprocess.run([sys.executable, '-u', 'auto.py'], cwd=work, env=env)
print('auto.py exit', r.returncode)
for f in glob.glob('/kaggle/working/runs/cand*'): os.remove(f)
