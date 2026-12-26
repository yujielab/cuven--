// 「文件」里的文件夹当片库（ios/Cuven/External/ExternalFolder.swift）：
//   SWIFTC=/路径/swiftc node tests/folder.mjs
// App 里真的那几个文件和一个小程序（folder/main.swift）一起编，系统的选取器、书签换成替身，文件夹是这台机器上普通的目录。
// 查的是：名字里什么字符都有、又大又深、加了删了文件重新收、同一份东西和放在 WebDAV 上的一段不差、放到一半拔了硬盘、
// 书签旧了坏了、内容还在网上的、共享卡死了不耽误别的、进去几次就出来几次。没有 swiftc 或 ffmpeg 就跳过。
//   FOLDER_DIR：样片放哪儿（默认临时目录，跑完删掉）；FOLDER_BIN：用编好的小程序；
//   APP：带着 MAIN=folder 编出来的 App（tools/typecheck/check.sh）时，连片库那一层一起查（步骤在 tools/typecheck/src/folder.swift）
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { Dav } from './external/dav.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url)), EXT = path.join(HERE, '../ios/Cuven/External');
const swiftc = [process.env.SWIFTC, 'swiftc'].find(c => c && spawnSync(c, ['--version']).status === 0);
if (!swiftc && !process.env.FOLDER_BIN || spawnSync('ffmpeg', ['-version']).status !== 0) { console.log('folder 0 0（没有 swiftc 或 ffmpeg，跳过）'); process.exit(0); }
let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x === undefined ? '' : JSON.stringify(x).slice(0, 900)); } };
const DIR = process.env.FOLDER_DIR ? path.resolve(process.env.FOLDER_DIR) : fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-folder-')), at = (...f) => path.join(DIR, ...f);
fs.mkdirSync(DIR, { recursive: true });
const clean = { ...process.env, no_proxy: '*', http_proxy: '', HTTP_PROXY: '', https_proxy: '', HTTPS_PROXY: '' };
const nap = s => new Promise(r => setTimeout(r, s * 1000));
const finish = () => { if (!process.env.FOLDER_DIR) fs.rmSync(DIR, { recursive: true, force: true }); console.log(`folder ${pass} ${fail}`); process.exit(fail ? 1 : 0); };

// ── 编、做样片 ─────────────────────────────────────────────────
const bin = process.env.FOLDER_BIN || at('folder');
if (!process.env.FOLDER_BIN) {
  const list = d => fs.readdirSync(d).filter(f => f.endsWith('.swift')).map(f => path.join(d, f));
  const only = /(External(Playback|Parts|More|Share|Gift|SeenFilms|Route|Shelf|Store(\+\w+)?|Browse|Cloud\w*|Pages|Pool\w*)|EmbyClient\+(State|Share))\.swift$/;
  const r = spawnSync(swiftc, ['-swift-version', '5', '-Onone', '-module-name', 'folder', '-module-cache-path', at('mc'), '-o', bin, ...list(EXT).filter(f => !only.test(f)), ...list(path.join(EXT, 'Remux')), ...list(path.join(EXT, 'Engine')),
    path.join(HERE, 'folder/main.swift'), path.join(HERE, 'external/server.swift'), path.join(HERE, 'external/stub.swift'), path.join(EXT, '../Core/TitleText.swift')], { encoding: 'utf8', maxBuffer: 1 << 27 });
  ok(r.status === 0, '编得过', (r.stderr || '').split('\n').filter(l => /error:/.test(l)).slice(0, 6));
  const mine = (r.stderr || '').split('\n').filter(l => /ExternalFolder\w*\.swift.*warning:/.test(l));
  ok(!mine.length, '没有警告', mine);
  if (r.status !== 0) finish();
}
const film = at('film.mkv'), clip = at('clip.mp4');
if (!fs.existsSync(at('done'))) {
  // 比「样片、广告」那条线（20 MB）大一些；画面是噪声，压不小
  const v = ['-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=size=640x360:rate=24,noise=alls=60:allf=t', '-f', 'lavfi', '-i', 'sine=440:sample_rate=48000', '-t', '24', '-threads', '2', '-c:v', 'libx264', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p', '-g', '48', '-b:v', '10M'];
  const a = spawnSync('ffmpeg', [...v, '-c:a', 'ac3', film], { encoding: 'utf8' }), b = spawnSync('ffmpeg', [...v, '-c:a', 'aac', clip], { encoding: 'utf8' });
  ok(a.status === 0 && b.status === 0 && fs.statSync(film).size > 21e6 && fs.statSync(clip).size > 21e6, '样片做得出来', [a.stderr, b.stderr]);
  fs.writeFileSync(at('done'), '');
}

// ── 小程序：一行一条命令 ─────────────────────────────────────────
class App {
  constructor() {
    this.p = spawn(bin, [], { stdio: ['pipe', 'pipe', 'inherit'], env: clean });
    this.n = 0; this.wait = new Map();
    readline.createInterface({ input: this.p.stdout }).on('line', l => { let j; try { j = JSON.parse(l); } catch { return; } this.wait.get(j.id)?.(j); this.wait.delete(j.id); });
    this.p.on('exit', (c, s) => { this.dead = `exit ${c} ${s}`; for (const f of this.wait.values()) f({ error: this.dead }); });
  }
  ask(op, o = {}, wait = 90_000) {
    const id = ++this.n;
    return new Promise(r => {
      if (this.dead) return r({ error: this.dead });
      const t = setTimeout(() => { this.wait.delete(id); r({ error: 'no answer' }); }, wait);
      this.wait.set(id, j => { clearTimeout(t); r(j); });
      this.p.stdin.write(JSON.stringify({ op, id, ...o }) + '\n');
    });
  }
  end() { this.p.stdin.end(); }
}
/** 稀疏文件：占不了多少硬盘，大小是真的 */
const put = (dir, rel, size = 30_000_000) => {
  const f = Buffer.isBuffer(rel) ? Buffer.concat([Buffer.from(dir + '/'), rel]) : path.join(dir, rel);
  if (!Buffer.isBuffer(rel)) fs.mkdirSync(path.dirname(f), { recursive: true });
  fs.writeFileSync(f, ''); fs.truncateSync(f, size);
};
const fresh = d => { fs.rmSync(at(d), { recursive: true, force: true }); fs.mkdirSync(at(d), { recursive: true }); return at(d); };
const words = c => [...c.movies.map(m => `M ${m.title}${m.year ? ' ' + m.year : ''} x${m.files.length}`), ...c.shows.flatMap(s => s.seasons.map(n => `S ${s.title}${s.year ? ' ' + s.year : ''} s${n.number}:${n.episodes.map(e => e.number)}`))].sort();
const same = (got, want, title) => ok(JSON.stringify(got) === JSON.stringify([...want].sort()), title, { got, want });
const files = c => [...c.movies.flatMap(m => m.files), ...c.shows.flatMap(s => s.seasons.flatMap(n => n.episodes.map(e => e.file)))];
const md5 = b => crypto.createHash('md5').update(b).digest('hex');
const get = async (u, o) => { const r = await fetch(u, { signal: AbortSignal.timeout(60_000), ...o }), b = Buffer.from(await r.arrayBuffer()); return { code: r.status, b, text: b.toString() }; };
/** 一份 HLS 从主列表起，每一样东西的内容 */
async function all(url) {
  const out = {}, base = url.replace(/[^/]*$/, ''), seen = new Set();
  const walk = async u => {
    if (seen.has(u)) return; seen.add(u);
    const r = await get(u);
    out[u.slice(base.length)] = `${r.code} ${md5(r.b)}`;
    if (!/\.m3u8/.test(u)) return;
    const next = [...r.text.matchAll(/URI="([^"]+)"/g)].map(m => m[1]).concat(r.text.split('\n').filter(l => l && l[0] !== '#'));
    for (const n of next) await walk(new URL(n, u).href);
  };
  await walk(url);
  return out;
}

const parts = {
  /** 名字里什么都有；系统的、隐藏的、当成一份东西的、链接 */
  async names() {
    const app = new App(), d = fresh('影视'), nfd = s => s.normalize('NFD');
    put(d, '电影/沙丘2 (2024)/沙丘2 (2024) - 2160p.mkv', 5_000_000_000);
    put(d, '电影/沙丘2 (2024)/沙丘2 (2024) - 1080p.mkv');
    fs.writeFileSync(path.join(d, '电影/沙丘2 (2024)/沙丘2 (2024) - 2160p.chs.srt'), '1\n00:00:01,000 --> 00:00:02,000\n你好\n');
    put(d, '电影/100% Wolf (2020).mkv'); put(d, '电影/Percent%41 (2018).mkv'); put(d, '电影/#Alive (2020)/#Alive? (2020).mkv');
    put(d, '电影/Movie 🎬 (2022).mkv'); put(d, '电影/两头空格 (2015) /两头空格 (2015) .mkv'); put(d, "电影/What's Up, Doc? (1972); a+b&c=d.mkv");
    put(d, nfd('电影/Amélie (2001)/Amélie (2001).mkv')); put(d, nfd('电影/千と千尋の神隠し が (2001).mkv'));
    put(d, '电影/Sing/disc.2016.iso', 4_000_000_000);
    for (const n of ['01', '02', '03']) put(d, `剧集/漫长的季节 (2023)/${n}.mkv`);
    for (const n of ['01', '02']) put(d, `剧集/Show (2020)/Season 1/S01E${n}.mkv`);
    const good = ['M 沙丘2 2024 x2', 'M 100% Wolf 2020 x1', 'M Percent%41 2018 x1', 'M #Alive 2020 x1', 'M Movie 🎬 2022 x1', 'M 两头空格 2015 x1', "M What's Up, Doc? 1972 x1", 'M Amélie 2001 x1', 'M 千と千尋の神隠し が 2001 x1',
      'S 漫长的季节 2023 s1:1,2,3', 'S Show 2020 s1:1,2'].map(s => s.normalize('NFC'));
    const bare = (await app.ask('pick', { dir: d }), await app.ask('catalog'));
    ok(!bare.error, '收得成', bare);
    const got = words(bare.catalog), iso = got.filter(w => /Sing|disc/.test(w));
    same(got.filter(w => !iso.includes(w)), good, '名字里什么字符都认得');
    // 下面这些加进去，收出来的一样都不多
    for (const x of ['.Trashes/501/扔掉的 (2020).mkv', '$RECYCLE.BIN/S-1-5/扔掉的 (2021).mkv', '@eaDir/a (2022).mkv', '#recycle/b (2022).mkv', 'System Volume Information/c (2022).mkv', '.Spotlight-V100/d (2022).mkv', '电影/._沙丘2 (2024).mkv', '电影/.隐藏 (2020).mkv',
      '照片.photoslibrary/originals/e (2022).mkv', '剪辑.fcpbundle/f (2022).mkv', '电影/小样 (2020).mkv']) put(d, x, x.includes('小样') ? 9_000_000 : 30_000_000);
    const outside = fresh('外面'); put(outside, '不该看见 (2020).mkv');
    fs.symlinkSync(outside, path.join(d, '链接')); fs.symlinkSync(path.join(outside, '不该看见 (2020).mkv'), path.join(d, '电影/链接 (2020).mkv')); fs.symlinkSync(d, path.join(d, '电影/绕回来'));
    spawnSync('mkfifo', [path.join(d, '电影/管子 (2020).mkv')]);
    const again = await app.ask('catalog');
    same(words(again.catalog), got, '系统的、隐藏的、包、链接、小样都不收');
    ok((await app.ask('catalog')).same, '没变过的，收出来还是手上那一份');
    // 每一份都打得开，大小是真的
    for (const f of files(again.catalog)) { const r = await app.ask('read', { file: f, ranges: [[0, 16]] }); ok(!r.error && r.size === f.size, `打得开：${f.name}`, r); }
    const dune = again.catalog.movies.find(m => m.title === '沙丘2').files.find(f => f.subs), t = await app.ask('text', { file: dune });
    ok(t.code === 200 && t.text.includes('你好') && t.lang === 'zh-Hans', '旁边的字幕取得到', t);
    ok(files(again.catalog).every(f => !f.href.includes(DIR) && f.href.startsWith('/' + encodeURIComponent('影视') + '/')), '清单里没有真正的路径', files(again.catalog)[0]);
    // 挑里面的文件夹
    const top = await app.ask('roots'), film = top.roots?.find(r => r.name === '电影'), in2 = await app.ask('roots', { in: film?.id });
    ok(JSON.stringify(top.roots?.map(r => r.name)) === JSON.stringify(['剧集', '电影']), '能挑里面的文件夹', top);
    ok(in2.roots?.some(r => r.name === 'Amélie (2001)') && !in2.roots.some(r => /绕回来|链接/.test(r.name)), '一层层往里翻', in2);
    const deep = await app.ask('roots', { in: in2.roots.find(r => r.name === 'Amélie (2001)').id });
    ok(!deep.error && deep.roots.length === 0, '名字拆开存的文件夹也进得去', deep);
    same(words((await app.ask('catalog', { roots: [film] })).catalog).filter(w => w[0] === 'S'), [], '只收挑过的');
    // 直接挑了一部剧、一部电影的文件夹：靠它自己的名字认
    await app.ask('drop', { forget: true });
    await app.ask('pick', { dir: path.join(d, '剧集/漫长的季节 (2023)') });
    same(words((await app.ask('catalog')).catalog), ['S 漫长的季节 2023 s1:1,2,3'], '挑的就是一部剧');
    await app.ask('drop', { forget: true });
    await app.ask('pick', { dir: path.join(d, '电影/沙丘2 (2024)') });
    same(words((await app.ask('catalog')).catalog), ['M 沙丘2 2024 x2'], '挑的就是一部电影');
    app.end();
  },

  /** 加了、删了、换了再收；改名、换地方挂、重新选取以后编号不变 */
  async refresh() {
    const app = new App(), d = fresh('盘'), key = async () => Object.fromEntries((await app.ask('catalog')).catalog.movies.map(m => [m.title, m.files[0].key]));
    put(d, 'Dune (2021).mkv'); put(d, 'Heat (1995).mkv');
    const a = await app.ask('pick', { dir: d, name: '我起的名字' }), k = await key();
    ok(a.kind === 'folder' && /^folder:\/\/[0-9a-f]{16}\//.test(a.server.base) && !a.server.base.includes(DIR), '地址里没有真正的路径', a.server);
    put(d, 'Arrival (2016).mkv'); fs.rmSync(path.join(d, 'Heat (1995).mkv'));
    const now = await key();
    ok(Object.keys(now).sort().join() === 'Arrival,Dune' && now.Dune === k.Dune, '加了的有，删了的没有', now);
    // 同一个再选一次
    const b = await app.ask('pick', { dir: d, who: 'again' });
    ok(b.id8 === a.id8 && b.server.name === '我起的名字', '同一个文件夹再加一次还是那一个，名字留着', b.server);
    // 在「文件」里改了名、换了地方挂：书签跟得上
    const e = at('盘 改了名'); fs.rmSync(e, { recursive: true, force: true }); fs.renameSync(d, e);
    await app.ask('gate', { move: [d, e] });
    await app.ask('drop'); await app.ask('drop', { who: 'again', forget: true });
    const c = await app.ask('pick', { dir: e, who: 'again' });
    ok(c.id8 === a.id8, '改了名以后再加，认得出是同一个', c.server);
    ok((await app.ask('catalog', { who: 'again' })).catalog.movies.find(m => m.title === 'Dune').files[0].key === k.Dune, '编号不变');
    // 别的文件夹是另一个
    put(fresh('另一个'), 'Dune (2021).mkv');
    ok((await app.ask('pick', { dir: at('另一个'), who: 'other' })).id8 !== a.id8, '别的文件夹是另一个');
    app.end();
  },

  /** 和放在 WebDAV 上的比：随便读哪一截、换封装出来的每一段 */
  async plays() {
    const app = new App(), d = fresh('家庭影院'), srt = '1\n00:00:01,000 --> 00:00:04,000\n这一句是旁边的字幕文件里的\n\n2\n00:00:10,000 --> 00:00:14,000\n后面还有一句\n';
    fs.mkdirSync(path.join(d, '电影')); fs.copyFileSync(film, path.join(d, '电影/Dune (2021) 100% [x264] a+b.mkv')); fs.copyFileSync(clip, path.join(d, '电影/Heat (1995).mp4')); fs.writeFileSync(path.join(d, '电影/Dune (2021) 100% [x264] a+b.zh.srt'), srt);
    const dav = await new Dav({ '电影/Dune (2021) 100% [x264] a+b.mkv': film, '电影/Heat (1995).mp4': clip, '电影/Dune (2021) 100% [x264] a+b.zh.srt': path.join(d, '电影/Dune (2021) 100% [x264] a+b.zh.srt') }, { auth: 'none' }).listen();
    await app.ask('pick', { dir: d }); await app.ask('dav', { who: 'dav', address: dav.address.replace('http://', '') });
    const A = (await app.ask('catalog')).catalog, B = (await app.ask('catalog', { who: 'dav' })).catalog;
    same(words(A), words(B), '和 WebDAV 上认出来的一样');
    const n = fs.statSync(film).size, mb = 1 << 20;
    for (const t of ['Dune', 'Heat']) {
      const f = A.movies.find(m => m.title === t).files[0], g = B.movies.find(m => m.title === t).files[0];
      // 三个数的是顺着往下读的
      const ranges = [[0, 16], [100, 700_000], [mb - 3, mb + 3], [n / 2 | 0, (n / 2 | 0) + 3 * mb], [n - 9, n + 50], [0, 5 * mb + 7, 1], [7 * mb + 1, 12 * mb, 1]].map(r => r.map(x => Math.min(x, n + 50)));
      const a = await app.ask('read', { file: f, ranges }), b = await app.ask('read', { who: 'dav', file: g, ranges });
      ok(!a.error && a.size === fs.statSync(t === 'Dune' ? film : clip).size && a.hash.length === ranges.length && a.hash.join() === b.hash?.join() && a.print === b.print, `${t}：读哪一截都一样`, { a, b });
      const x = await app.ask('open', { file: f }), y = await app.ask('open', { who: 'dav', file: g });
      ok(!x.error && !y.error && x.hls === (t === 'Dune'), `${t}：打得开`, { x, y });
      if (x.error || y.error) continue;
      if (x.hls) {
        const p = await all(x.url), q = await all(y.url), text = Object.keys(p).filter(k => /\.vtt/.test(k));
        ok(Object.keys(p).length > 8 && Object.values(p).every(v => v.startsWith('200 ')), `${t}：每一段都给`, p);
        ok(JSON.stringify(p) === JSON.stringify(q), `${t}：每一段和 WebDAV 上的一样`, { p, q });
        ok(text.length > 0, `${t}：旁边的字幕在菜单里`, Object.keys(p));
      } else {
        const p = await get(x.url), q = await get(y.url), r = { headers: { Range: `bytes=${5 * mb}-${6 * mb}` } };
        ok(p.code === 200 && md5(p.b) === md5(q.b), `${t}：整份一样`, [p.code, p.b.length, q.b.length]);
        ok(md5((await get(x.url, r)).b) === md5((await get(y.url, r)).b), `${t}：拖到中间也一样`);
      }
      await app.ask('close', { token: x.token }); await app.ask('close', { token: y.token });
    }
    dav.close();
    // 用完了从文件夹里出来
    await app.ask('drop');
    let left; for (let i = 0; i < 40; i++) { left = await app.ask('gate'); if (left.busy === 0) break; await nap(0.1); }
    ok(left.busy === 0 && left.entered > 0, '进去几次就出来几次', left);
    app.end();
  },

  /** 放到一半、收到一半拔了硬盘；插回去接着来；书签旧了、坏了 */
  async unplug() {
    const app = new App(), d = fresh('移动硬盘'), gone = at('拔下来的'); fs.rmSync(gone, { recursive: true, force: true });
    fs.copyFileSync(film, path.join(d, 'Dune (2021).mkv')); for (let i = 0; i < 40; i++) put(d, `剧集/Show ${i} (2020)/S01E01.mkv`);
    const pull = async () => { fs.renameSync(d, gone); await app.ask('gate', { unplugged: true }); }, plug = async () => { fs.renameSync(gone, d); await app.ask('gate', { unplugged: false }); };
    await app.ask('pick', { dir: d });
    const c = (await app.ask('catalog')).catalog, f = c.movies[0].files[0], x = await app.ask('open', { file: f }), list = (await get(new URL((await get(x.url)).text.split('\n').filter(l => l && l[0] !== '#')[0], x.url))).text;
    const seg = list.split('\n').filter(l => l && l[0] !== '#'), media = new URL((await get(x.url)).text.split('\n').filter(l => l && l[0] !== '#')[0], x.url).href;
    ok((await get(new URL(seg[0], media))).code === 200, '开头放得出');
    await pull();
    const t0 = Date.now(), r = await app.ask('read', { file: f, ranges: [[9e6, 9.5e6]] });
    // 打开着的文件，系统还留着；从头找的就找不到了
    await app.ask('close', { token: x.token }); await app.ask('drop');
    const s = await app.ask('pick', { dir: d, who: 'gone' });
    ok(s.error, '不在的加不进来', s);
    ok(Date.now() - t0 < 20_000 && (r.error === undefined || r.error === 'folder not connected'), '拔了以后不卡着', [Date.now() - t0, r.error]);
    await plug(); await app.ask('drop', { who: 'gone', forget: true }); await app.ask('drop', { forget: true });
    await app.ask('pick', { dir: d }); const full = await app.ask('catalog');
    await pull();
    // 一边收着一边拔（下面这一次：根还在的时候开始，马上没了）
    for (const [op, o] of [['catalog', {}], ['check', {}], ['roots', {}], ['read', { file: f, ranges: [[0, 16]] }], ['open', { file: f }]]) {
      if (op === 'read') await app.ask('gate', {});
      const e = await app.ask(op, o);
      ok(e.error === 'folder not connected' || op === 'read' || op === 'open' ? e.error === undefined || e.error === 'folder not connected' : false, `${op}：说的是没连上`, e);
      if (op === 'catalog') ok(e.brief === '未连接' && /重新选取/.test(e.says) && e.took < 10, '说得清、不拖', e);
    }
    await plug();
    const back = await app.ask('catalog');
    ok(!back.error && back.same, '插回去和拔之前一样', back.error);
    // 收到一半没了：要么整份，要么说没连上；不能拿半份当成全部
    for (let i = 0; i < 26; i++) {
      await app.ask('start'); await nap(i < 6 ? 0.002 * i * i : i % 10 * 0.0004); await pull();
      const e = await app.ask('end');
      ok(e.error === 'folder not connected' || e.catalog && words(e.catalog).length === words(full.catalog).length, `收到一半拔了（${i}）`, e.error ?? words(e.catalog).length);
      await plug();
    }
    // 拔了以后系统还留着一个空文件夹
    fs.renameSync(d, gone); fs.mkdirSync(d); await app.ask('gate', { unplugged: true });
    const empty = await app.ask('catalog');
    ok(empty.error === 'folder not connected', '留着一个空的，不当成全删了', empty);
    fs.rmdirSync(d); await plug();
    // 书签旧了换新的，坏了请人重新选取
    await app.ask('gate', { stale: true }); await nap(0.1);
    ok(!(await app.ask('catalog')).error, '书签旧了照样用');
    ok((await app.ask('gate')).renewed.length === 1, '换来的新书签交出去存', (await app.ask('gate')).renewed);
    await app.ask('drop'); await app.ask('pick', { dir: d }); await app.ask('gate', { broken: true });
    const bad = await app.ask('catalog');
    ok(bad.error === 'folder access lost' && bad.brief === '需要重新选取', '书签坏了请人重新选取', bad);
    await app.ask('gate', { broken: false });
    // 里面一个文件夹进不去：别的照收，它里面原来的留着
    if (process.getuid?.() !== 0) {
      fs.chmodSync(path.join(d, '剧集'), 0); const e = await app.ask('catalog'); fs.chmodSync(path.join(d, '剧集'), 0o755);
      ok(!e.error && words(e.catalog).length === words(full.catalog).length, '一个文件夹进不去，原来的留着', e.error);
    }
    // 放着的那份被换掉、删掉
    fs.rmSync(path.join(d, 'Dune (2021).mkv')); await app.ask('drop'); await app.ask('pick', { dir: d });
    const e = await app.ask('open', { file: f });
    ok(e.error === 'file removed', '只是文件没了，说的是文件', e);
    fs.symlinkSync(film, path.join(d, 'Dune (2021).mkv'));
    ok((await app.ask('open', { file: f })).error === 'file removed', '后来换成指到外面的链接：不开', e);
    app.end();
  },

  /** 又大又深：不卡、停得下、有上限 */
  async big() {
    const app = new App(), d = fresh('大');
    for (let i = 0; i < 1500; i++) { fs.mkdirSync(path.join(d, `电影/Film ${i} (${1950 + i % 70})`), { recursive: true }); put(d, `电影/Film ${i} (${1950 + i % 70})/Film ${i} (${1950 + i % 70}) 1080p.mkv`); }
    fs.mkdirSync(path.join(d, '一个文件夹里')); for (let i = 0; i < 6000; i++) put(d, `一个文件夹里/Piece ${i} (${1950 + i % 70}).mkv`);
    let deep = d; for (let i = 0; i < 40; i++) { deep = path.join(deep, `第${i}层`); fs.mkdirSync(deep); } put(deep, '最底下 (2020).mkv');
    await app.ask('pick', { dir: d });
    await app.ask('start'); await nap(0.05);
    const live = await app.ask('roots');
    ok(!live.error && live.took < 5, '收着的时候别的照做', live.took);
    const c = await app.ask('end');
    ok(!c.error && c.catalog.movies.length === 6000 && c.catalog.truncated, '收到上限为止', c.error ?? c.catalog.movies.length);
    ok(c.took < 60, '不慢', c.took);
    await app.ask('drop', { forget: true }); await app.ask('pick', { dir: d });
    await app.ask('start'); await nap(0.05); await app.ask('stop');
    const e = await app.ask('end');
    ok(e.error === 'cancelled' && e.took < 2, '说停就停', e);
    app.end();
  },

  /** 内容还在网上的：不碰它；叫系统去下，下完了放。共享卡死了：到时候说，别的事照做 */
  async away() {
    const app = new App(), d = fresh('云盘');
    fs.copyFileSync(film, path.join(d, 'Dune (2021).mkv')); fs.copyFileSync(clip, path.join(d, 'Heat (1995).mp4')); fs.writeFileSync(path.join(d, '.Arrival (2016).mkv.icloud'), 'stub');
    await app.ask('gate', { away: ['Dune (2021).mkv'] }); await app.ask('pick', { dir: d });
    const c = (await app.ask('catalog')).catalog, f = c.movies.find(m => m.title === 'Dune').files[0], h = c.movies.find(m => m.title === 'Heat').files[0], s = c.movies.find(m => m.title === 'Arrival')?.files[0];
    same(words(c), ['M Arrival 2016 x1', 'M Dune 2021 x1', 'M Heat 1995 x1'], '还没下来的也列着');
    const a = await app.ask('open', { file: f });
    ok(a.error === 'not on this device' && a.took < 2, '不在这台设备上的不去等', a);
    ok((await app.ask('gate')).fetched.length === 0, '只是打开，不叫系统去下');
    ok((await app.ask('away', { file: s })).here === false && s.size === undefined, '老的 iCloud 占位文件也认得', s);
    ok((await app.ask('away', { file: f, fetch: true })).here === false, '叫系统去下');
    let there = false; for (let i = 0; i < 30 && !there; i++) { await nap(0.1); there = (await app.ask('away', { file: f })).here; }
    ok(there && !(await app.ask('open', { file: f })).error, '下完了就放');
    ok((await app.ask('gate')).fetched.join() === 'Dune (2021).mkv', '只叫了那一部');
    // 一碰就不回来：半分钟内说得出，等着的时候清单照收
    await app.ask('drop', { forget: true }); await app.ask('pick', { dir: d }); await app.ask('catalog');
    await app.ask('gate', { hang: 40 });
    const stuck = app.ask('open', { file: h }); await nap(0.3);
    const list = await app.ask('catalog');
    ok(!list.error && list.took < 3, '一份卡住了，清单照收', list.took);
    const e = await stuck;
    ok(e.error === 'folder not connected' && e.took > 20 && e.took < 32, '卡住了到时候说', e);
    app.p.kill('SIGKILL');
  },
};

for (const [name, f] of Object.entries(parts)) {
  if (process.env.FOLDER_ONLY && !process.env.FOLDER_ONLY.split(',').includes(name)) continue;
  try { await f(); } catch (e) { ok(false, `${name}：半路断了`, String(e?.stack ?? e).split('\n').slice(0, 3).join(' ')); }
}
if (process.env.APP) {
  const r = spawnSync(process.env.APP, [fresh('片库'), film], { encoding: 'utf8', env: clean, timeout: 110_000 }), m = /^folder: (\d+) passed, (\d+) failed$/m.exec(r.stdout || '');
  for (const l of (r.stdout || '').split('\n')) if (/^✗/.test(l)) console.log(l);
  ok(m, '片库那一层：跑完了', (r.stdout + r.stderr).slice(-600));
  if (m) { pass += +m[1]; fail += +m[2]; }
}
finish();
