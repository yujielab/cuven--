// 本机看样子：node www/serve.mjs <片子和图片的文件夹> [端口]。在装了 wrangler（或 miniflare）的文件夹里跑。
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import { build } from './build.mjs';

const need = createRequire(path.join(process.cwd(), 'x.js'));
const { Miniflare, convertV4MiniflareOptions: old = o => o } = (() => { try { return createRequire(need.resolve('wrangler'))('miniflare'); } catch { return need('miniflare'); } })();

/** 真的 Worker 跑在本机；dir 里的文件当成桶里的 */
export async function world(dir, { port = 0, bindings = {} } = {}) {
  const f = build(), mf = new Miniflare(old({
    modules: Object.entries(f).map(([p, contents]) => ({ type: p === 'worker.js' ? 'ESModule' : 'Text', path: p, contents })),
    compatibilityDate: '2026-12-01', r2Buckets: { MEDIA: 'cuven-www' }, bindings, host: '127.0.0.1', port,
  }));
  const box = await mf.getR2Bucket('MEDIA');
  const walk = async (d, at = '') => { for (const e of fs.readdirSync(d, { withFileTypes: true })) { const p = path.join(d, e.name), k = at + e.name; e.isDirectory() ? await walk(p, k + '/') : await box.put(k, fs.readFileSync(p)); } };
  if (dir) await walk(dir);
  return { mf, box };
}
if (process.argv[1]?.endsWith('serve.mjs')) { const { mf } = await world(process.argv[2], { port: Number(process.argv[3] ?? 8790) }); console.log(String(await mf.ready)); }
