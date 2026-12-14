// 用网页版 pair.js 本身算一份码纹理（第 0 个测试向量），Windows 版的测试拿它比对（口令 v3 的 PBKDF2 不用了：账户后端换成 security.cuven.us，密码交给后端核对）
// node gen-fixtures.mjs  （仓库根目录下的 web/pair.js、pairing/model/cpc1-vectors.json）
import fs from 'node:fs';
import vm from 'node:vm';
const root = new URL('../../../', import.meta.url).pathname;
const src = fs.readFileSync(root + 'web/pair.js', 'utf8');
const ctx = { window: {}, Math, Float32Array, Uint8Array, Array };
vm.createContext(ctx); vm.runInContext(src, ctx);
const P = ctx.window.CuvenPair;
const v = JSON.parse(fs.readFileSync(root + 'pairing/model/cpc1-vectors.json', 'utf8'))[0];
const G = P.SPEC.codeGrid, m = P.modulationGrid(P.cellSigns(v.id, v.secret), G);
const px = Buffer.alloc(G * G);
for (let i = 0; i < m.length; i++) px[i] = Math.max(0, Math.min(255, Math.round(m[i] / P.SPEC.codeScale * 255)));
fs.writeFileSync('fixtures/grid0.bin', px);
console.log('grid', G);
