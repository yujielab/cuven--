// 往前多读的那一截（ios/Cuven/External/ExternalAhead.swift）：EXTERNAL_ONLY=ahead node tests/external.mjs
// 装一台平均给得比放得快、隔一会儿就断一阵的服务器，照放的快慢一段一段地要，数卡了几回、开了几条连接。钟走得比真的快。
// Linux 的 URLSession 按不住（见 ExternalBody.hold）：没有这一截时「内存里满了就不收」由服务器这头代着算
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import { Dav } from './dav.mjs';
import * as Disc from './disc.mjs';

const nap = ms => new Promise(r => setTimeout(r, ms));
const md5 = b => crypto.createHash('md5').update(b).digest('hex');

/** rate：一秒给几个字节；gap(过了几毫秒)：这会儿断着没有；refuse：断着的时候连接也掐掉；room()：那头还装得下几个字节 */
export class Line {
  constructor(files, o = {}) { Object.assign(this, { files, rate: Infinity, gap: () => false, refuse: false, room: () => Infinity, piece: Infinity, used_: {} }, o); this.log = []; this.live = new Set(); this.most = 0; }
  async listen() {
    this.server = http.createServer((q, r) => this.answer(q, r));
    await new Promise(r => this.server.listen(0, '127.0.0.1', r));
    this.url = `http://127.0.0.1:${this.server.address().port}`;
    this.began = Date.now();
    this.beat = setInterval(() => this.tick(), 10);
    this.last = Date.now();
    return this;
  }
  close() { clearInterval(this.beat); this.server.closeAllConnections(); this.server.close(); }
  get down() { return this.gap(Date.now() - this.began); }
  /** 长的那几条（跟着播放的），不算读索引、字幕的小请求 */
  get opens() { return this.log.filter(e => e.code === 206 && (!e.asked || e.asked > 1 << 20)); }
  answer(q, r) {
    q.resume();
    const f = this.files[q.url.slice(1).split('?')[0]], m = /^bytes=(\d+)-(\d*)$/.exec(q.headers.range || ''), e = { path: q.url, from: m ? +m[1] : 0, asked: m?.[2] ? +m[2] - +m[1] + 1 : 0, sent: 0, at: Date.now() };
    this.log.push(e);
    if (this.refuse && this.down) { e.code = 0; return q.socket.destroy(); }
    // 像网盘：每次给一条到别的主机去的直链，用几次就作废；一次最多给一小截
    if (this.uses && !q.url.includes('?')) {
      this.links = (this.links ?? 0) + 1;
      e.code = 302;
      r.writeHead(302, { Location: `${this.url.replace('127.0.0.1', 'localhost')}${q.url}?${this.links}`, 'Content-Length': 0 });
      return r.end();
    }
    if (this.uses && (this.used_[q.url] = (this.used_[q.url] ?? 0) + 1) > this.uses) { e.code = 403; r.writeHead(403, { 'Content-Length': 0 }); return r.end(); }
    if (!f) { e.code = 404; r.writeHead(404); return r.end(); }
    const size = fs.statSync(f).size, end = Math.min(m?.[2] ? +m[2] + 1 : size, e.from + this.piece);
    e.code = 206;
    r.writeHead(206, { 'Content-Length': end - e.from, 'Content-Range': `bytes ${e.from}-${end - 1}/${size}` });
    r.flushHeaders();
    const one = { e, r, fd: fs.openSync(f, 'r'), at: e.from, end, wet: false };
    this.live.add(one);
    this.most = Math.max(this.most, [...this.live].filter(x => x.end - x.e.from > 1 << 20).length);
    r.on('drain', () => { one.wet = false; });
    r.on('error', () => {});
    r.on('close', () => { if (this.live.delete(one)) fs.closeSync(one.fd); });
  }
  tick() {
    const now = Date.now(), t = now - this.last;
    this.last = now;
    if (this.down) { if (this.refuse) for (const x of [...this.live]) x.r.destroy(); return; }
    let budget = Math.min(this.rate * t / 1000, 32 << 20);
    for (const x of this.live) {
      if (x.wet) continue;
      const long = x.end - x.e.from > 1 << 20;
      let n = Math.min(budget, x.end - x.at, long ? this.room(x) : Infinity);
      while (n >= 1 && !x.wet) {
        const b = Buffer.alloc(Math.min(256 << 10, Math.floor(n)));
        fs.readSync(x.fd, b, 0, b.length, x.at);
        x.at += b.length; x.e.sent += b.length; n -= b.length; budget -= b.length;
        x.wet = !x.r.write(b);
      }
      if (x.at >= x.end) { this.live.delete(x); fs.closeSync(x.fd); x.r.end(); }
    }
  }
}

export async function ahead({ App, ok, sh, at, get, VX }) {
  // 六分钟，两秒一段；MP4 是同一份，另加一份 TS 走引擎
  const LONG = 360;
  if (!fs.existsSync(at('ahead.mkv'))) {
    const lines = Array.from({ length: LONG / 4 }, (_, i) => { const c = s => new Date(s * 1000).toISOString().slice(11, 23).replace('.', ','); return `${i + 1}\n${c(i * 4 + 1)} --> ${c(i * 4 + 3)}\nLine ${i + 1}\n`; });
    fs.writeFileSync(at('ahead.srt'), lines.join('\n'));
    const r = await sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=size=480x270:rate=24', '-f', 'lavfi', '-i', 'sine=440:sample_rate=48000', '-i', at('ahead.srt'), '-t', `${LONG}`,
      '-map', '0:v', '-map', '1:a', '-map', '1:a', '-map', '2:s', '-c:v', 'libx264', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p', '-g', '48', '-b:v', '1500k', '-minrate', '1500k', '-maxrate', '1500k', '-bufsize', '1500k', '-nal-hrd', 'cbr', '-c:a', 'ac3', '-c:s', 'srt', '-cluster_time_limit', '1000', at('ahead.mkv')], 110_000);
    const s = await sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', '-i', at('ahead.mkv'), '-map', '0:v', '-map', '0:a:0', '-c', 'copy', at('ahead.mp4')]);
    const t = await sh('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', '-i', at('ahead.mkv'), '-map', '0:v', '-map', '0:a:0', '-c', 'copy', '-f', 'mpegts', at('ahead.ts')]);
    ok(!r.code && !s.code && !t.code, '往前多读：样片做得出来', [r.err, s.err, t.err]);
  }
  const files = { 'ahead.mkv': at('ahead.mkv'), 'ahead.mp4': at('ahead.mp4'), 'ahead.ts': at('ahead.ts') }, size = fs.statSync(at('ahead.mkv')).size, rate = size / LONG;
  /** 一个新的小程序打开一部。speed：钟快几倍（规矩里的秒数照旧是片子的秒数） */
  const root = at('spool');
  const start = async (line, name, { rules = {}, on = true, ...more } = {}) => {
    const app = new App();
    await app.ask('ahead', { root, rules: { lead: 1 << 20, part: 1 << 20, ...rules }, free: 50e9, ...more });
    const o = await app.ask('raw', { url: `${line.url}/${name}` });
    if (o.error) throw new Error(`打不开 ${name}：${o.error}`);
    const list = (await get(new URL('v.m3u8', o.url))).text.split('\n').filter(l => l && l[0] !== '#');
    const state = x => app.ask('ahead', { token: o.token, ...x });
    if (on) await state({ on: true });
    return { app, o, list, state, seg: i => get(new URL(list[i], o.url)), end: async () => { const b = await app.ask('close', { token: o.token }); app.end(); return b; } };
  };
  /** 手上开着的、已经除了名的文件（只有 Linux 看得到） */
  const held = app => { try { return fs.readdirSync(`/proc/${app.p.pid}/fd`).filter(f => { try { return fs.readlinkSync(`/proc/${app.p.pid}/fd/${f}`).includes(root); } catch { return false; } }).length; } catch { return null; } };
  const left = () => { try { return fs.readdirSync(root).length; } catch { return 0; } };
  const until = async (f, s = 20) => { const t = Date.now() + s * 1000; while (Date.now() < t) { if (await f()) return true; await nap(50); } return false; };
  const LINUX = process.platform === 'linux';

  // ── 该是什么样：不限速、不往前多读，每段的内容 ──
  const plain = await new Line(files).listen(), ref = await start(plain, 'ahead.mkv', { on: false }), want = [];
  for (let i = 0; i < ref.list.length; i++) want.push(md5((await ref.seg(i)).b));
  const idle = await ref.state();
  ok(ref.list.length > 30 && idle.end === 0 && !left() && held(ref.app) === (LINUX ? 0 : null), '往前多读：没在放的那一部一个字节都不存', [ref.list.length, idle]);
  const seconds = LONG / ref.list.length;
  console.log(`  往前多读：样片 ${ref.list.length} 段，一段 ${Math.round(seconds * 10) / 10} 秒，一秒 ${Math.round(rate / 1024)} KB`);
  await ref.end();
  /** 第 t 秒在第几段 */
  const seg = t => Math.floor(t / seconds);

  /** 照放的快慢一段一段地要：播放器手上最多攒 hold 秒（4K 的它自己也就攒这么多）。回卡了几回、各多久（片子的秒数） */
  async function watch(film, line, speed, hold = 8, from = 0, to = film.list.length) {
    const t0 = Date.now(), now = () => (Date.now() - t0) / 1000 * speed, stalls = [], wrong = [];
    let started, shift = 0, had = 0;
    for (let i = from; i < to; i++) {
      // 攒够了先不要
      while (started !== undefined && had - (now() - started - shift) > hold) await nap(5);
      // 正要的这一段（末尾那个簇可能多出几秒）总收得完
      line.used = size * (i + 1) / want.length + rate * 2;
      let r = await film.seg(i);
      // 播放器碰上 503 过一会儿自己再要
      for (let n = 0; r.code !== 200 && n < 40; n++) { await nap(200); r = await film.seg(i); }
      if (md5(r.b) !== want[i]) wrong.push([i, r.code, r.b.length]);
      const played = started === undefined ? 0 : now() - started - shift;
      if (started === undefined) started = now(); else if (played > had) { stalls.push(played - had); shift += played - had; }
      had += seconds;
    }
    return { stalls, wrong, first: started };
  }

  // ── 1. 平均给得比放得快三成，一分钟里断十几秒 ──
  const SPEED = 12, gaps = Array.from({ length: 12 }, (_, i) => [i * 60 + 30, i * 60 + 30 + [12, 18, 15][i % 3]]);
  const bumpy = () => new Line(files, { rate: rate * SPEED * 1.3 / 0.75, gap: ms => { const t = ms / 1000 * SPEED; return gaps.some(([a, b]) => t >= a && t < b); } });
  const [a, b] = await Promise.all([bumpy().listen(), bumpy().listen()]);
  const [was, is] = await Promise.all([start(a, 'ahead.mkv', { on: false }), start(b, 'ahead.mkv')]);
  // 以前：内存里最多压着 24 MB，一秒 60 Mbit 的片子是三秒多
  a.room = x => Math.max(0, (a.used ?? rate * 2) + rate * 3.4 - x.at);
  a.began = b.began = Date.now();
  let peak = 0;
  const eye = setInterval(async () => { const s = await is.state(); peak = Math.max(peak, s.reserve || 0); }, 200);
  const [before, after] = await Promise.all([watch(was, a, SPEED), watch(is, b, SPEED)]);
  clearInterval(eye);
  const sum = l => Math.round(l.reduce((x, y) => x + y, 0) * 10) / 10;
  console.log(`  往前多读：以前卡 ${before.stalls.length} 回、共 ${sum(before.stalls)} 秒，现在 ${after.stalls.length} 回、共 ${sum(after.stalls)} 秒；连接 ${a.opens.length} → ${b.opens.length}；最多攒了 ${Math.round(peak)} 秒`);
  ok(before.stalls.length >= 3 && sum(after.stalls) < sum(before.stalls) / 4 && after.stalls.length <= 1, '往前多读：断断续续的线路，卡得少多了', [before.stalls, after.stalls]);
  ok(!before.wrong.length && !after.wrong.length, '往前多读：每一段和不多读时一样', [before.wrong, after.wrong]);
  ok(b.opens.length <= a.opens.length && b.most === 1, '往前多读：连接不比以前多，同时只有一条', [a.opens.map(e => [e.from, e.asked]), b.opens.map(e => [e.from, e.asked]), b.most]);
  await was.end(); await is.end(); a.close(); b.close();

  // ── 2. 攒够了，网没了：接着放；回来从断的那个字节接上 ──
  {
    const line = await new Line(files, { rate: rate * 60, refuse: true }).listen(), film = await start(line, 'ahead.mkv', { rules: { seconds: 80, behind: 90 } });
    let off = false;
    line.gap = () => off;
    for (let i = 0; i < 4; i++) await film.seg(i);
    ok(await until(async () => { const s = await film.state(); return s.reserve >= 75; }), '往前多读：停着也接着攒，攒到为止', await film.state());
    if (LINUX) ok(held(film.app) > 0 && left() === 0, '往前多读：文件一建好就除了名', [held(film.app), left()]);
    await nap(300);
    const full = await film.state();
    ok(full.reserve < 80 + 20, '往前多读：够了就停', full);
    off = true;
    await nap(50);
    const n = line.log.length, got = [];
    for (let i = 4; i < seg(70); i++) got.push(md5((await film.seg(i)).b) === want[i]);
    ok(got.every(Boolean), '往前多读：没有网，攒着的照放', got);
    // 字幕、音轨也从这一截里出，不去碰服务器
    const [text, sound] = await Promise.all([get(new URL(`s0/${seg(60)}.vtt`, film.o.url)), get(new URL(`a1/${seg(60)}.m4s`, film.o.url))]);
    ok(text.code === 200 && /Line \d+/.test(text.text) && sound.code === 200 && sound.b.length > 1000, '往前多读：没有网，字幕和音轨也在', [text.code, text.text.slice(0, 80), sound.code]);
    const stop = await film.state();
    off = false;
    await film.state({ wake: true });
    ok(await until(async () => (await film.state()).end > stop.end + rate * 10), '往前多读：网回来了接着攒', [stop, await film.state()]);
    const next = line.log.slice(n).find(e => e.code === 206);
    ok(next?.from === stop.end, '往前多读：从断的那个字节接上', [next, stop]);
    const rest = [];
    for (let i = seg(70); i < want.length; i++) rest.push(md5((await film.seg(i)).b) === want[i]);
    ok(rest.every(Boolean), '往前多读：接上以后一直到片尾，内容不变', rest.length);
    await film.end(); line.close();
  }

  // ── 3. 跳来跳去：在这一截里的不另开；跳远了才开；关了什么都不剩 ──
  {
    const line = await new Line(files, { rate: rate * 200 }).listen(), film = await start(line, 'ahead.mkv', { rules: { seconds: 100 } });
    for (let i = 0; i < seg(20); i++) await film.seg(i);
    await until(async () => (await film.state()).reserve > 90);
    const n = line.opens.length, good = [];
    for (const i of [30, 34, 10, 14, 80, 84, 24, 28].map(seg)) good.push(md5((await film.seg(i)).b) === want[i]);
    ok(good.every(Boolean) && line.opens.length === n, '往前多读：往前往后跳一点，不另开连接', [good, n, line.opens.length]);
    const far = Math.round(want.length * 0.7);
    for (let i = far; i < far + 5; i++) good.push(md5((await film.seg(i)).b) === want[i]);
    ok(good.every(Boolean) && line.opens.length === n + 1, '往前多读：跳远了只开一条', [n, line.opens.length]);
    const moved = await film.state();
    ok(moved.live && moved.start > size * 0.5, '往前多读：跳远了，从新的地方重新攒', moved);
    // 乱跳、要一半就断
    let seed = 11;
    const any = k => { seed = (seed * 48271) % 2147483647; return seed % k; }, wrong = [];
    for (let i = 0; i < 40; i++) {
      const k = any(want.length), u = new URL(film.list[k], film.o.url);
      if (any(3) === 0) {
        const c = new AbortController(), r = await fetch(u, { signal: c.signal }).catch(() => null);
        await r?.body?.getReader().read().catch(() => {});
        c.abort();
      } else for (const j of [k, k + 1, k + 2]) { if (j >= want.length) break; const r = await film.seg(j); if (md5(r.b) !== want[j]) wrong.push([j, r.code]); }
    }
    ok(!wrong.length && line.most <= 3, '往前多读：乱跳，内容不变，同时开着的不多', [wrong, line.most]);
    // 关了播放器（rest）、整个关掉，都马上放手
    await film.state({ on: false });
    const gone = await film.state();
    ok(gone.end === 0 && gone.disk === 0 && left() === 0 && (!LINUX || await until(() => held(film.app) === 0, 3)), '往前多读：不放了，一点不剩', [gone, held(film.app), left()]);
    await film.end();
    ok(await until(() => line.live.size === 0, 5), '往前多读：关了，连接也断了', line.live.size);
    line.close();
  }

  // ── 4. 磁盘写不进去、快满了：和没有它一样放 ──
  for (const [name, o, check] of [
    ['写不进去', { quota: 3 << 20 }, (s, most) => s.end === 0 && most > 0],
    ['剩得不多了', { rules: { floor: 60e9 } }, (s, most) => s.end === 0 && most === 0],
    ['按流量计费', { thrifty: true }, s => s.live && s.reserve < 90],
  ].slice(LINUX ? 0 : 1)) {
    const line = await new Line(files, { rate: rate * 40 }).listen(), film = await start(line, 'ahead.mkv', o), wrong = [];
    let most = 0;
    for (let i = 0; i < 8; i++) { const r = await film.seg(i); if (md5(r.b) !== want[i]) wrong.push(i); for (let n = 0; n < 6; n++) { most = Math.max(most, (await film.state()).end); await nap(15); } }
    await nap(1500);
    const s = await film.state();
    ok(check(s, most), `往前多读：${name}`, [s, most]);
    for (let i = 8; i < want.length; i++) { const r = await film.seg(i); if (md5(r.b) !== want[i]) wrong.push([i, r.code]); }
    ok(!wrong.length && line.most <= 2, `往前多读：${name}，片子照放`, [wrong, line.most, line.opens.length]);
    await film.end();
    ok(left() === 0, `往前多读：${name}，不留东西`, left());
    line.close();
  }

  // ── 5. 停久了断开，接着放再接上 ──
  {
    const line = await new Line(files, { rate: rate * 30 }).listen(), film = await start(line, 'ahead.mkv', { rules: { seconds: 60, idle: 1 } });
    for (let i = 0; i < 4; i++) await film.seg(i);
    ok(await until(() => line.live.size === 0, 15), '往前多读：攒够了、停久了，断开不占着', line.live.size);
    const s = await film.state(), n = line.opens.length, good = [];
    for (let i = 4; i < seg(200); i++) good.push(md5((await film.seg(i)).b) === want[i]);
    ok(s.reserve > 50 && good.every(Boolean) && line.opens[n]?.from === s.end, '往前多读：接着放，从停下的地方接着收', [s, line.opens.slice(n).map(e => e.from)]);
    await film.end(); line.close();
  }

  // ── 6. 原样转的 MP4：要一大截、放手、再要，共用一条 ──
  {
    const whole = async (film, step) => {
      const n = film.o.virtualSize, h = crypto.createHash('md5'), out = Buffer.alloc(n);
      let p = 0, turns = 0;
      while (p < n) {
        const c = new AbortController(), r = await fetch(film.o.url, { headers: { Range: `bytes=${p}-` }, signal: c.signal });
        const w = r.body.getReader(), most = p + step;
        turns++;
        while (p < most) { const { done, value } = await w.read(); if (done) break; out.set(value, p); p += value.length; }
        c.abort();
        // 播放器常常退回去一点再要
        if (p < n && turns % 3 === 0) p -= 300_000;
      }
      return { md5: h.update(out).digest('hex'), turns };
    };
    const line = await new Line(files, { rate: 60 << 20 }).listen(), off = await start(line, 'ahead.mp4', { on: false }).catch(e => ({ e }));
    ok(!off.e, '往前多读：MP4 打得开', String(off.e));
    const want4 = await whole(off, Infinity), n = line.opens.length;
    const film = await start(line, 'ahead.mp4');
    const got = await whole(film, 5 << 20), used = line.opens.length - n, s = await film.state();
    ok(got.md5 === want4.md5 && got.turns > 10, '往前多读：MP4 放手再要，一个字节不差', [got, want4]);
    ok(used <= 2 && s.end > 0, '往前多读：MP4 不每次另开一条', [used, got.turns, s]);
    // 乱要一气，要一半就走（借的那条连接正等着服务器）：后面的人照样拿得全。用小的那部：这里按不住，走了的那条会一直收到底
    {
      const side = await new Line({ 'film.mp4': at('film.mp4') }, { rate: 200 << 20 }).listen(), bad = [];
      let seed = 5;
      const any = k => { seed = (seed * 48271) % 2147483647; return seed % k; };
      for (const on of [false, true]) {
        const f = await start(side, 'film.mp4', { on, rules: { lead: 200_000 } }), real = Buffer.from(await (await fetch(f.o.url)).arrayBuffer());
        for (let i = 0; i < 400; i++) {
          const from = any(real.length - 700_000), c = new AbortController(), r = await fetch(f.o.url, { headers: { Range: `bytes=${from}-` }, signal: c.signal });
          const w = r.body.getReader(), least = any(2) ? 0 : 650_000, l = [];
          let n = 0;
          try { while (n < least || !l.length) { const { done, value } = await w.read(); if (done) break; l.push(value); n += value.length; } } catch (e) { bad.push([on, i, from, n, String(e)]); }
          if (n < least || !Buffer.concat(l).equals(real.subarray(from, from + n))) bad.push([on, i, from, n]);
          if (any(4) === 0) await nap(any(8));
          c.abort();
        }
        await f.end();
      }
      ok(!bad.length, 'MP4 要一半就走，后面的人照样拿得全', [bad.length, ...bad]);
      side.close();
    }
    // 跳到后面再回来
    const part = async a => Buffer.from(await (await fetch(film.o.url, { headers: { Range: `bytes=${a}-${a + (2 << 20)}` } })).arrayBuffer());
    const one = await part(3 << 20), two = await part(film.o.virtualSize - (6 << 20)), again = await part(3 << 20);
    ok(one.equals(again) && two.length === one.length, '往前多读：MP4 跳来跳去');
    // 发到一半断了、一直接不上：只能掐断，收到的都是影片里的，不夹着别的
    const start_ = 3 << 20, whole_ = Buffer.concat([again, await part(5 << 20)]);
    line.rate = 1 << 20;
    const cut = await fetch(off.o.url, { headers: { Range: `bytes=${start_}-` } }), bits = [];
    line.gap = () => bits.length > 0;
    line.refuse = true;
    let broke = false;
    try { for await (const d of cut.body) bits.push(Buffer.from(d)); } catch { broke = true; }
    const some = Buffer.concat(bits).subarray(0, 2 << 20);
    ok(broke && some.length > 0 && some.equals(whole_.subarray(0, some.length)) && !Buffer.concat(bits).includes('HTTP/1.1'), 'MP4 发到一半断了：不夹着别的内容', [broke, some.length]);
    line.refuse = false; line.gap = () => false; line.rate = 60 << 20;
    await off.end(); await film.end();
    ok(left() === 0 && await until(() => line.live.size === 0, 5), '往前多读：MP4 关了不留东西');
    line.close();
  }

  // ── 网盘：直链用几次就作废，一次只给一小截 ──
  {
    const line = await new Line(files, { rate: rate * 60, uses: 3, piece: 9 << 20 }).listen(), film = await start(line, 'ahead.mkv'), good = [];
    for (let i = 0; i < want.length; i++) { const r = await film.seg(i); good.push(md5(r.b) === want[i]); }
    const s = await film.state();
    ok(good.every(Boolean) && s.end === size && line.log.some(e => e.code === 403), '往前多读：直链作废了要新的，接着收', [good.filter(x => !x).length, s, line.log.map(e => e.code).join()]);
    await film.end(); line.close();
  }

  // ── 7. 引擎拆的 TS ──
  if (VX) {
    const line = await new Line(files, { rate: 60 << 20 }).listen(), off = await start(line, 'ahead.ts', { on: false }), all = async f => { const l = []; for (let i = 0; i < f.list.length; i++) l.push(md5((await f.seg(i)).b)); return l; };
    const w = await all(off), n = line.opens.length, film = await start(line, 'ahead.ts'), g = await all(film), s = await film.state();
    ok(w.length > 30 && w.join() === g.join(), '往前多读：引擎拆的，每一段一样', w.filter((x, i) => x !== g[i]).length);
    ok(s.end > rate * 100 && line.opens.length - n <= n, '往前多读：引擎也从这一截里读，连接不多', [s, n, line.opens.length - n]);
    await off.end(); await film.end();
    ok(left() === 0 && await until(() => line.live.size === 0, 5), '往前多读：引擎关了不留东西');
    line.close();
  }

  // ── 光盘镜像：放服务器上的往前存，下载在本机的不再存一份（清单里认光盘要解码库） ──
  if (VX) {
    const iso = at('ahead.iso'), dir = at('kept-ahead'), app = new App();
    fs.writeFileSync(iso, Disc.image({ 'Movie/film.mkv': fs.readFileSync(at('ahead.mkv')) }, { bluray: false }));
    fs.rmSync(dir, { recursive: true, force: true });
    const dav = await new Dav({ '沙丘 (2021)/沙丘.2021.1080p.iso': iso }, { auth: 'none' }).listen();
    await app.ask('ahead', { root, free: 50e9, rules: { lead: 1 << 20, part: 1 << 20 } });
    await app.ask('find', { kind: 'webdav', address: dav.address });
    await app.ask('signin', { user: '', password: '' });
    const file = (await app.ask('catalog')).catalog?.movies[0]?.files[0], ends = [], bad = [];
    for (const open of [() => app.ask('open', { file }), async () => { await app.ask('keep', { file, dir, piece: 4 << 20 }); return app.ask('kept', { dir }); }]) {
      const o = await open(), l = o.url ? (await get(new URL('v.m3u8', o.url))).text.split('\n').filter(x => x && x[0] !== '#') : [];
      await app.ask('ahead', { token: o.token, on: true });
      for (let i = 0; i < 5; i++) if (!l[i] || md5((await get(new URL(l[i], o.url))).b) !== want[i]) bad.push([i, o.error]);
      await nap(300);
      ends.push((await app.ask('ahead', { token: o.token })).end);
      if (o.token) await app.ask('close', { token: o.token });
    }
    ok(ends[0] > 0 && ends[1] === 0 && !bad.length, '往前多读：光盘镜像，下载好的不再存一份', [ends, bad]);
    app.end(); dav.close(); fs.rmSync(iso); fs.rmSync(dir, { recursive: true, force: true });
  }

  // ── 8. 大的：都在本机的文件里，不堆在内存里 ──
  {
    const MB = 1 << 20, n = 400, big = at('ahead-big.mp4'), head = Buffer.alloc(16);
    fs.copyFileSync(at('ahead.mp4'), big);
    head.writeUInt32BE(1); head.write('mdat', 4, 'latin1'); head.writeBigUInt64BE(BigInt(16 + n * MB), 8);
    const fd = fs.openSync(big, 'a');
    fs.writeSync(fd, head);
    for (let i = 0; i < n; i++) fs.writeSync(fd, Buffer.alloc(MB, i % 251));
    fs.closeSync(fd);
    const line = await new Line({ 'big.mp4': big }, { rate: 120 * MB }).listen(), app = new App();
    await app.ask('ahead', { root, free: 50e9, rules: { part: 8 * MB, seconds: 3600 } });
    const o = await app.ask('raw', { url: `${line.url}/big.mp4` });
    await app.ask('ahead', { token: o.token, on: true });
    const r = await new Promise((y, no) => http.get(o.url, { headers: { Range: 'bytes=0-' } }, y).on('error', no)), h = crypto.createHash('md5');
    let read = 0;
    const weigh = async () => Math.round(+(await sh('ps', ['-o', 'rss=', '-p', `${app.p.pid}`])).out / 1024);
    r.on('data', d => { read += d.length; h.update(d); });
    await until(() => read > 40 * MB);
    r.pause();
    const there = await until(async () => (await app.ask('ahead', { token: o.token })).disk > 300 * MB, 30), rss = await weigh(), s = await app.ask('ahead', { token: o.token });
    ok(there && s.memory < 4 * MB && rss < 190, '往前多读：攒了几百 MB，内存里没有多', { s, rss });
    const t = Date.now();
    r.resume();
    await new Promise(y => { r.on('end', y); r.on('close', y); });
    ok(read === o.virtualSize && line.opens.length === 1, '往前多读：大文件一条连接读到底', [read, o.virtualSize, line.opens.map(e => [e.from, e.sent])]);
    console.log(`  往前多读：攒着 ${Math.round(s.disk / MB)} MB 时内存 ${rss} MB，读回来一秒 ${Math.round((read / MB - 40) / ((Date.now() - t) / 1000))} MB`);
    await app.ask('close', { token: o.token });
    app.end(); line.close(); fs.rmSync(big, { force: true });
  }
}
