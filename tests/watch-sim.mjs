// 一起看的同步引擎（ios/Cuven/Core/WatchParty.swift、WatchSync.swift）在这台机器上真的跑：配上假的播放器和假的房间服务器
// （带网络延迟、起步快慢、缓冲、锁屏、断网），一个场景一个进程，一起跑，两分钟左右。
// 用法：SWIFTC=<swiftc> node tests/watch-sim.mjs [仓库目录] [只跑的场景，例如 basics:19,alone:3]
//   basics：校时、对齐、开播、拖进度条、卡顿、换输出、重连……
//   external：自己服务器上的影片（借出、借来、换季、收回、断线）
//   alone：只剩自己（锁屏、来电、卡住）、投到电视、断线（短的、超过 90 秒、当中换集）、离开再回去
// 机器很忙时（负载比核数高很多）个别场景会差出容差：单独再跑一遍那几个
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const args = process.argv.slice(2);
const ROOT = path.resolve(args.find(a => fs.existsSync(path.join(a, 'ios'))) || path.join(HERE, '..'));
const only = (args.find(a => /^(basics|alone|external):/.test(a)) || '').split(',').filter(Boolean);
const swiftc = process.env.SWIFTC || 'swiftc';
if (spawnSync(swiftc, ['--version']).status !== 0) { console.log('watch-sim: 找不到 swiftc，跳过（环境变量 SWIFTC 指定在哪）'); process.exit(0); }

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'watch-sim-'));
const src = f => fs.readFileSync(path.join(ROOT, 'ios/Cuven/Core', f), 'utf8');
// 引擎原样用，只换掉系统的框架和网络连接；末尾接上测试要看的几个内部量
const views = fs.readFileSync(path.join(ROOT, 'ios/Cuven/UI/WatchPartyViews.swift'), 'utf8'), link = views.indexOf('\nenum WatchLink {');
const engine = src('WatchParty.swift').replace(/^import (AVFoundation|UIKit)$/gm, '')
  .replaceAll('URLSession(configuration: .default)', 'FakeSession()').replaceAll('URLSessionWebSocketTask', 'FakeSocket')
  + views.slice(link, views.indexOf('\n}\n', link) + 3) + fs.readFileSync(path.join(HERE, 'watch-sim/Hooks.swift'), 'utf8');
fs.writeFileSync(path.join(dir, 'WatchParty.swift'), engine);
fs.writeFileSync(path.join(dir, 'WatchSync.swift'), src('WatchSync.swift'));
// 借用服务器的路径、清单和票：用真的那几份
const external = ['Core/Obfuscation.swift', 'Core/TitleText.swift', 'External/ExternalModels.swift', 'External/ExternalLoan.swift'].map(f => path.join(ROOT, 'ios/Cuven', f));

const run = (cmd, a, opt = {}) => new Promise(done => {
  let out = '';
  const p = spawn(cmd, a, opt);
  p.stdout.on('data', d => { out += d; });
  p.stderr.on('data', d => { out += d; });
  p.on('close', code => done({ code, out }));
});

const kinds = { basics: [], alone: [], external: [] };
await Promise.all(Object.keys(kinds).map(async k => {
  const m = path.join(dir, k);
  fs.mkdirSync(m);
  const main = fs.readFileSync(path.join(HERE, `watch-sim/${k}.swift`), 'utf8');
  fs.writeFileSync(path.join(m, 'main.swift'), main);
  // 有哪些场景：一行一个「(编号, "标题", {」
  kinds[k] = [...main.matchAll(/^ {4}\((\d+), "/gm)].map(x => +x[1]);
  const r = await run(swiftc, ['-swift-version', '5', '-Onone', '-o', path.join(m, 'sim'),
    path.join(HERE, 'watch-sim/Stubs.swift'), path.join(HERE, 'watch-sim/Net.swift'), path.join(dir, 'WatchParty.swift'), path.join(dir, 'WatchSync.swift'), ...external, path.join(m, 'main.swift')]);
  if (r.code !== 0) { console.log(`✗ ${k} 编不过\n` + r.out.split('\n').filter(l => /error:/.test(l)).slice(0, 20).join('\n')); process.exit(1); }
}));

const jobs = Object.entries(kinds).flatMap(([k, l]) => l.map(n => ({ k, n }))).filter(j => !only.length || only.includes(`${j.k}:${j.n}`));
let bad = 0, checks = 0;
await Promise.all(jobs.map(async ({ k, n }) => {
  // 各有各的本机存储（记着的房间、学到的起步快慢）
  const home = path.join(dir, `${k}-${n}`);
  fs.mkdirSync(home);
  const r = await run(path.join(dir, k, 'sim'), [String(n)], { env: { ...process.env, HOME: home } });
  checks += (r.out.match(/✓/g) || []).length;
  if (r.code === 0 && !r.out.includes('✗')) return;
  bad++;
  console.log(`✗ ${k}:${n}\n` + r.out.split('\n').filter(l => /━━|▸|✗|✓/.test(l)).join('\n'));
}));
fs.rmSync(dir, { recursive: true, force: true });
console.log(`watch-sim: ${jobs.length} 个场景，${checks} 项通过，${bad} 个场景没过`);
process.exit(bad ? 1 : 0);
