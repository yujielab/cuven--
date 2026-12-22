// [933] VPS 自查怎么看日志：panel 开头的全算、一天长多少、多久写满、什么时候才叫人；只看，不改级别、不删文件
import { pathToFileURL, fileURLToPath } from 'node:url';
import path from 'node:path';
const worker = (await import(pathToFileURL(path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'worker.js')).href)).default;
let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x) : ''); } };
const okj = o => new Response(JSON.stringify(o), { status: 200 });
let LOGS, ROT, LEVEL, FREE, calls, kv, skew = 0;
const now0 = Date.now.bind(Date); Date.now = () => now0() + skew;
const H = 3600000, MB = 1e6;
globalThis.fetch = async (url, init) => {
  const p = new URL(url).pathname.slice(1), b = JSON.parse(init.body || '{}'); calls.push([p, b]);
  switch (p) {
    case 'core/version': return okj({ version: 'v1.76.0' });
    case 'core/stats': return okj({ elapsedTime: 90000, transferring: [] });
    case 'operations/about': return okj({ total: 25e9, used: 25e9 - FREE, free: FREE });
    // 真的 rclone 认 _filter；这里故意把别的文件也回过来，看它认不认得出
    case 'operations/list': return okj({ list: LOGS.map(([Name, Size]) => ({ Name, Path: Name, Size })).concat({ Name: 'private-notes.log', Size: 5e9 }) });
    case 'operations/stat': return okj({ item: ROT ? { Name: 'cuven-panel' } : null });
    case 'options/get': return LEVEL == null ? new Response('{"error":"couldn\'t find method"}', { status: 404 }) : okj({ main: { LogLevel: LEVEL, UserAgent: 'UA-PRIVATE' } });
  }
  return okj({});
};
const fresh = () => { LOGS = [['panel.log', 3 * MB]]; ROT = 0; LEVEL = 'INFO'; FREE = 13.8e9; calls = []; kv = new Map(); };
const env = { LINK_KEY: 'k', VPS_PASS: 'pw', CFG: { get: async k => kv.get(k) ?? null, put: async (k, v) => void kv.set(k, String(v)), delete: async k => void kv.delete(k) } };
const health = async () => (await worker.fetch(new Request('https://transfer.cuven.us/api/link/health', { method: 'POST', headers: { 'x-cuven-link': 'k' }, body: '{}' }), env)).json();
const codes = j => j.todo.map(x => x.code).join();
/** 过 days 天，每天长 per，一小时问一次 */
const live = async (days, per) => { let j; for (let i = 0; i < days * 24; i += 3) { skew += 3 * H; LOGS[0][1] += per / 8; j = await health(); } return j; };
let j;

fresh(); j = await health();
ok(j.log.bytes === 3 * MB && j.log.files === 1 && j.log.level === 'INFO' && j.log.rotate === 0 && j.log.perDay === undefined && !j.todo.length, '头一次：有多大、什么级别；还不知道长多快，不瞎说', j);
ok(!/private-notes|UA-PRIVATE/.test(JSON.stringify(j) + JSON.stringify([...kv])), '别的文件、别的设置不看、不记');
fresh(); LOGS = [['panel.log', 60 * MB], ['panel-2026-12-01T03-04-05.000.log', 100 * MB], ['panel-2026-12-09T03-04-05.000.log', 1200 * MB]]; j = await health();
ok(j.log.files === 3 && j.log.bytes === 1360 * MB && codes(j) === 'log' && /3 个文件/.test(j.todo[0].say), 'rclone 自己切出来的旧日志也算进去', j);

fresh(); j = await live(3, 2 * MB);
ok(Math.abs(j.log.perDay - 2 * MB) < 0.2 * MB && j.log.days > 5000 && !j.todo.length, '一天 2 MB：算得出要很多年，不叫人', j.log);
fresh(); LOGS[0][1] = 1500 * MB; j = await live(3, 2 * MB);
ok(!j.todo.length, '已经 1.5 GB、但长得很慢：不叫人', j);
fresh(); j = await live(2, 400 * MB);
ok(j.log.days < 60 && codes(j) === 'log' && /天写满磁盘/.test(j.todo[0].say) && /日志自动截断/.test(j.todo[0].say), '一天 400 MB：还没到 1 GB 就先说，带上还有几天', j);
fresh(); ROT = 1; j = await live(2, 400 * MB);
ok(j.log.rotate === 1 && !j.todo.length, '自动截断装了：不叫人（每天会自己截）', j);
LOGS[0][1] = 1.5e9; j = await health(); ok(codes(j) === 'log' && /没管住/.test(j.todo[0].say), '装了还是过了 1 GB：说没管住', j);
fresh(); await live(1, 40 * MB); LOGS[0][1] = 0; j = await live(1, 40 * MB);
ok(j.log.perDay > 30 * MB, '中间截断过：不倒扣', j.log);
ok(JSON.parse(kv.get('tf:logs')).length <= 10, '6 小时才记一次', kv.get('tf:logs'));
fresh(); LEVEL = 'DEBUG'; j = await health(); ok(codes(j) === 'debug' && /INFO/.test(j.todo[0].say), '开着 DEBUG：提醒调回去', j);
LEVEL = 7; j = await health(); ok(j.log.level === 'DEBUG', '级别是数字也认得', j.log);
LEVEL = null; j = await health(); ok(j.ok === 1 && j.log.level === undefined && j.log.bytes === 3 * MB, '老 rclone 问不到级别：别的照常', j);
ok(!calls.some(c => /options\/set|core\/command|delete|purge|quit/.test(c[0])) && calls.filter(c => c[0] === 'options/get').every(c => c[1].blocks === 'main'), '只看：没改级别、没删文件、没重启；只问 main 那一块');
console.log(fail ? `✗ 日志自查 ${pass} 项通过，${fail} 项失败` : `✓ 日志自查 ${pass} 项全部通过`);
process.exit(fail ? 1 : 0);
