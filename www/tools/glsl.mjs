// 把 site/reel.wgsl 翻成 WebGL 2 用的 GLSL，存进 site/reel.gl.json：node www/tools/glsl.mjs [naga 在哪儿]
// naga 是 wgpu 的着色器翻译工具：cargo install naga-cli。改了 reel.wgsl 就要跑一次，build.mjs 会核对两边是不是同一版。
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const site = path.join(path.dirname(fileURLToPath(import.meta.url)), '../site'), src = path.join(site, 'reel.wgsl'), naga = process.argv[2] ?? 'naga', dir = fs.mkdtempSync(path.join(os.tmpdir(), 'glsl-'));
const code = fs.readFileSync(src, 'utf8'), out = { of: crypto.createHash('sha256').update(code).digest('hex').slice(0, 16) };
for (const [name, stage] of [['vq', 'vertex'], ['fq', 'fragment'], ['vd', 'vertex'], ['fd', 'fragment']]) {
  const to = path.join(dir, `${name}.${stage === 'vertex' ? 'vert' : 'frag'}`);
  execFileSync(naga, ['--profile', 'es300', '--entry-point', name, '--shader-stage', stage, src, to], { stdio: 'pipe' });
  let s = fs.readFileSync(to, 'utf8');
  // naga 照 wgpu 的习惯把画面上下倒过来（它后面会再倒一次），这里直接画到画布上，不用倒
  s = s.replace(/\n\s*gl_Position\.yz = [^;]+;/, '');
  const [first, ...rest] = s.split('\n');
  out[name] = first + '\n' + rest.map(l => l.trim()).filter(Boolean).map(l => l.startsWith('#') ? `\n${l}\n` : l).join(' ').replace(/ ?\n ?/g, '\n').replace(/\n+/g, '\n').replace(/ ?([=+\-*/<>?:,;(){}]) ?/g, '$1').replace(/_e(\d)/g, 'e$1');
}
fs.writeFileSync(path.join(site, 'reel.gl.json'), JSON.stringify(out) + '\n');
console.log(Object.entries(out).map(([k, v]) => `${k} ${v.length}`).join('  '));
