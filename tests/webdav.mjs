// 外接影片库的 WebDAV 那一块（ios/Cuven/External/ 的 WebDAVClient.swift、WebDAVXML.swift、ExternalNaming.swift）：
//   SWIFTC=/路径/swiftc node tests/webdav.mjs [--record]
// 名字表（webdav/names.txt）、文件夹表（webdav/layouts.txt）、各家回应的样本、内存里的假服务器、快慢：每次都跑。
// 真的服务器：找得到哪个跑哪个（rclone、wsgidav、apache2、nginx + dav-ext、lighttpd），都没有就跳过。
//   WEBDAV_TOOLS：不想装进系统时，指 dpkg -x / pip install --target 解开的目录（几个用冒号隔开）
//   WEBDAV_DIR：样片、编出来的东西、服务器的日志放哪儿（默认临时目录，跑完删掉）
//   --record：让这几台服务器列一遍样本文件夹，回应存进 webdav/fixtures/（只挑几个响应都长得不一样的）
// 找不到 swiftc 时整份跳过
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url)), ROOT = path.join(HERE, '..'), DATA = path.join(HERE, 'webdav');
const DIR = process.env.WEBDAV_DIR ? path.resolve(process.env.WEBDAV_DIR) : fs.mkdtempSync(path.join(os.tmpdir(), 'cuven-webdav-'));
fs.mkdirSync(DIR, { recursive: true });
const RECORD = process.argv.includes('--record');
let pass = 0, fail = 0;
const ok = (c, n, x) => { if (c) pass++; else { fail++; console.log('✗', n, x !== undefined ? JSON.stringify(x).slice(0, 1200) : ''); } };

/** 从源码里原样剪一段：从 mark 那一行起，到和它配对的右花括号 */
const cut = (src, mark) => {
  const at = src.indexOf(mark);
  for (let i = src.indexOf('{', at), n = 0; at >= 0 && i >= 0 && i < src.length; i++) {
    if (src[i] === '{') n++; else if (src[i] === '}' && --n === 0) return src.slice(at, i + 1);
  }
  throw new Error('源码里找不到：' + mark);
};

// ── 编 ─────────────────────────────────────────────────────
const swiftc = [process.env.SWIFTC, 'swiftc'].find(c => c && spawnSync(c, ['--version']).status === 0);
if (!swiftc) { console.log('swift 0 0（没有 swiftc，跳过）'); process.exit(0); }
const SOURCES = ['External/ExternalModels.swift', 'External/WebDAVXML.swift', 'External/WebDAVClient.swift', 'External/ExternalNaming.swift', 'Core/TitleText.swift', 'Core/FileName.swift'].map(f => path.join(ROOT, 'ios/Cuven', f));
function build(name, flags) {
  const exe = path.join(DIR, name);
  // 有解码的库（只看有没有，不链接）：TS、AVI… 也算影片
  const r = spawnSync(swiftc, ['-swift-version', '5', '-I', path.join(ROOT, 'ios/Vendor/CuvenVx/include'), ...flags, ...SOURCES, path.join(DATA, 'main.swift'), '-o', exe], { encoding: 'utf8', maxBuffer: 1 << 26, cwd: DIR });
  const mine = (r.stderr || '').split('\n').filter(l => /(WebDAV\w+|ExternalNaming)\.swift.*warning:/.test(l));
  ok(r.status === 0, '编得过', (r.stderr || '').split('\n').filter(l => /error:/.test(l)).slice(0, 6));
  ok(!mine.length, '没有警告', mine);
  if (r.status !== 0) finish();
  return exe;
}
/** 跑一遍：✗ 的行和说明照样打出来，数归到一起；回它打的每一行 */
function take(out, title) {
  const lines = out.split('\n'), r = /^RESULT (\d+) (\d+)$/m.exec(out);
  for (const l of lines) if (!/^(NAME\t|RESULT )/.test(l) && l) console.log(l);
  ok(r, `${title}：跑完了`, out.slice(-300));
  if (r) { pass += +r[1]; fail += +r[2]; console.log(`${title} ${r[1]} ${r[2]}`); }
  return lines;
}
function finish() {
  if (!process.env.WEBDAV_DIR) fs.rmSync(DIR, { recursive: true, force: true });
  console.log(`webdav ${pass} ${fail}`);
  process.exit(fail ? 1 : 0);
}

const exe = build('test', []);

// ── 不连网的 ─────────────────────────────────────────────────
const run = (file, args) => spawnSync(file, args, { encoding: 'utf8', maxBuffer: 1 << 28 }).stdout || '';
const offline = RECORD ? [] : take(run(exe, ['offline', DATA]), 'offline');

// 交给片库接口的文件名：Worker 真的那段代码（Stream_v25.js）读得出是哪一部
if (!RECORD) {
  const src = fs.readFileSync(path.join(ROOT, 'Stream_v25.js'), 'utf8');
  const part = (a, b) => { const i = src.indexOf(a), j = src.indexOf(b, i); if (i < 0 || j < 0) throw new Error('Stream_v25.js 换了写法：' + a); return src.slice(i, j); };
  const file = path.join(DIR, 'mt.mjs');
  fs.writeFileSync(file, [part('const AUTO_TAG_RE', 'function autoTag('), cut(src, 'function autoTag('), part('const MT_NATIVE', 'async function mtSearch('), cut(src, 'function parseFilename('), 'export { parseFilename, mtNorm };'].join('\n'));
  const { parseFilename, mtNorm } = await import(file);
  const flat = s => mtNorm(s).replace(/ /g, '');
  let n = 0;
  for (const l of offline) {
    if (!l.startsWith('NAME\t')) continue;
    const e = JSON.parse(l.slice(5)), p = parseFilename(e.name);
    // 「2012 世界末日」：中文、外文分开各搜各的，合起来还是这个片名
    const want = [e.title, e.original].filter(Boolean).map(flat), both = p => [p.zh + p.en, p.en + p.zh].map(flat).includes(want[0]);
    // 只拿片名和年份去问（ExternalShelf 的 ExternalBook.query 那样拼）
    const q = parseFilename(`${e.title.replace(/[[\]{}【】/\\]/g, ' ').replace(/\s+/g, ' ').trim()}${e.year && ` (${e.year})`}${e.tv ? ' - S01E01' : ''}.mkv`);
    ok(([q.zh, q.en].some(g => g && flat(g) === want[0]) || both(q)) && q.year === e.year && q.tv === e.tv, `拿片名去问也读得出：${e.title}`, { year: e.year, got: [q.zh, q.en, q.alt, q.year, q.tv] });
    if (e.tv) continue;        // 分集的名字只用来读规格
    n++;
    // 「钢铁侠1.2008.mkv」：片名去掉了 1，文件名照旧
    const got = [p.zh, p.en, p.alt].filter(Boolean).map(flat).map(g => want.includes(g.replace(/1$/, '')) ? g.replace(/1$/, '') : g);
    // 一部的第二份可能是另一个译名（盗梦空间 / 全面启动.Inception）：对得上一个就行
    ok(got.some(g => want.includes(g)) && (!e.first || got.every(g => want.includes(g))) || both(p), `片库接口读得出片名：${e.name}`, { want: [e.title, e.original], got: [p.zh, p.en, p.alt] });
    ok(p.year === e.year, `片库接口读得出年份：${e.name}`, { want: e.year, got: p.year });
    // 《预告犯》：接口见了「预告」就当花絮，它自己的规矩
    // 自己拍的「婚礼花絮」不拿去问
    ok(!p.tv && (!p.extra || e.bare || /预告犯/.test(e.name)), `片库接口不当成剧集、花絮：${e.name}`);
  }
  ok(n > 200, '有两百多个名字给片库接口读过', n);
  take(run(build('speed', ['-O', '-wmo']), ['speed']), 'speed');
}

// ── 真的服务器 ───────────────────────────────────────────────
const TOOLS = (process.env.WEBDAV_TOOLS || '').split(':').filter(Boolean).map(d => path.resolve(d));
const LIBS = TOOLS.flatMap(d => ['usr/lib/x86_64-linux-gnu', 'usr/lib/aarch64-linux-gnu', 'usr/lib/lighttpd'].map(l => path.join(d, l))).filter(d => fs.existsSync(d));
const find = name => [...TOOLS.flatMap(d => ['usr/bin', 'usr/sbin', 'bin'].map(b => path.join(d, b))), ...(process.env.PATH || '').split(':'), '/usr/sbin'].map(d => path.join(d, name)).find(f => fs.existsSync(f));
const beside = (exe, ...l) => l.map(r => path.join(path.dirname(exe), r)).find(f => fs.existsSync(f));
const env = { ...process.env, LD_LIBRARY_PATH: [...LIBS, process.env.LD_LIBRARY_PATH].filter(Boolean).join(':') };
const USER = 'tester', PASS = 'not-a-secret-1';
const started = [];
const root = process.getuid?.() === 0;

/** 文件路径（NFC）→ ExternalPath.hash 那 16 位：写在文件开头，取回来对得上才算取对了 */
function hash(s) {
  const M = (1n << 64n) - 1n;
  let h = 0xcbf29ce484222325n;
  for (const b of Buffer.from(s.normalize('NFC'))) h = ((h ^ BigInt(b)) * 0x100000001b3n) & M;
  h ^= h >> 33n; h = (h * 0xff51afd7ed558ccdn) & M;
  h ^= h >> 33n; h = (h * 0xc4ceb9fe1a85ec53n) & M;
  h ^= h >> 33n;
  return h.toString(16).padStart(16, '0');
}

/** 稀疏文件：占不了多少硬盘，大小是真的 */
function put(dir, rel, size) {
  const f = path.join(dir, rel);
  fs.mkdirSync(path.dirname(f), { recursive: true });
  fs.writeFileSync(f, hash(rel));
  fs.truncateSync(f, size);
  const t = Date.UTC(2024, 4, 6, 7, 8, 9) / 1000;
  fs.utimesSync(f, t, t);
}

const LIVE = path.join(DIR, 'tree'), SAMPLE = path.join(DIR, 'sample');
/** 名字里什么字符都有的一棵树，和收出来该是什么样 */
function plant() {
  const files = {}, add = (rel, size = 30_000_000) => { put(LIVE, rel, size); files[rel] = size; };
  add('电影/沙丘2 (2024)/沙丘2 (2024) - 2160p.mkv', 5_000_000_000);
  add('电影/沙丘2 (2024)/沙丘2 (2024) - 2160p.chs&eng.ass', 4000);
  add('电影/沙丘2 (2024)/Subs/沙丘2 (2024) - 1080p.en.srt', 4000);
  add('电影/沙丘2 (2024)/沙丘2 (2024) - 1080p.mkv');
  add('电影/Amélie (2001)/Amélie (2001).mkv'.normalize('NFC'));
  add('电影/Les Misérables (2012)/Les Misérables (2012).mkv'.normalize('NFD'));
  add('电影/千と千尋の神隠し が (2001).mkv'.normalize('NFD'));
  add("电影/What's Up, Doc? (1972)/What's Up, Doc? (1972).mkv");
  add('电影/#Alive (2020)/#Alive (2020).mkv');
  add('电影/100% Wolf (2020).mkv');
  add('电影/Percent%41 (2018).mkv');
  add('电影/Tom & Jerry + Friends = 2; (2021).mkv');
  add('电影/Movie 🎬 (2022).mkv');
  add('电影/A "Quoted" <Title> (2014).mkv');
  add('电影/  两头空格 (2015).mkv');
  add('电影/~tilde! $5 @home (2016).mkv');
  add('电影/说明.txt', 40);
  for (const n of ['01', '02', '03']) add(`剧集/漫长的季节 (2023)/${n}.mkv`);
  for (const n of ['01', '02']) add(`剧集/Show #1 (2020)/Season 1/Show #1 - S01E${n} - What? 50% + 1.mkv`);
  for (const n of ['01', '02']) add(`动漫/[字幕组][番名][${n}][1080p][简体].mkv`);
  add('.hidden/x.2020.mkv');
  add('@eaDir/y.2020.mkv');
  add('#recycle/z.2020.mkv');
  fs.mkdirSync(path.join(LIVE, '空文件夹'), { recursive: true });
  const lines = ['M 沙丘2 y2024 x2', 'M Amélie y2001 x1', 'M Les Misérables y2012 x1', 'M 千と千尋の神隠し が y2001 x1', "M What's Up, Doc? y1972 x1", 'M #Alive y2020 x1', 'M 100% Wolf y2020 x1', 'M Percent%41 y2018 x1',
    'M Tom & Jerry + Friends = 2 y2021 x1', 'M Movie 🎬 y2022 x1', 'M A Quoted <Title> y2014 x1', 'M 两头空格 y2015 x1', 'M tilde! $5 home y2016 x1',
    'S 漫长的季节 y2023 s1:1-3', 'S Show #1 y2020 s1:1-2', 'S 番名 s1:1-2'].map(l => l.normalize('NFC'));
  const f = path.join(DIR, 'expect.json');
  fs.writeFileSync(f, JSON.stringify({ files, lines, hidden: ['.hidden', '@eaDir', '#recycle'] }));
  // 录样本用的那个文件夹
  put(SAMPLE, '影视/沙丘2 (2024).mkv', 4_096_000);
  put(SAMPLE, '影视/100% Wolf & a+b #1.mkv', 123);
  fs.mkdirSync(path.join(SAMPLE, '影视/电影'), { recursive: true });
  return f;
}

const freePort = () => new Promise(r => { const s = net.createServer(); s.listen(0, '127.0.0.1', () => { const { port } = s.address(); s.close(() => r(port)); }); });
const ask = (port, method, p, headers = {}, body) => new Promise(done => {
  const q = http.request({ host: '127.0.0.1', port, method, path: p, headers }, r => { const l = []; r.on('data', d => l.push(d)); r.on('end', () => done({ status: r.statusCode, body: Buffer.concat(l).toString() })); });
  q.on('error', () => done(null));
  q.setTimeout(3000, () => q.destroy());
  q.end(body);
});

/** 每台：怎么起来、地址里的路径。回 null = 这台机器上起不来 */
const SERVERS = {
  rclone(dir, port) {
    const x = find('rclone');
    return x && { cmd: [x, 'serve', 'webdav', dir, '--addr', `127.0.0.1:${port}`, '--user', USER, '--pass', PASS, '--config', path.join(DIR, 'rclone.conf')], home: '' };
  },
  wsgidav(dir, port, at) {
    const x = find('wsgidav');
    if (!x) return null;
    const f = path.join(at, 'wsgidav.json');
    fs.writeFileSync(f, JSON.stringify({ host: '127.0.0.1', port, provider_mapping: { '/': dir }, simple_dc: { user_mapping: { '*': { [USER]: { password: PASS } } } }, http_authenticator: { accept_basic: true, accept_digest: true, default_to_digest: true }, verbose: 1 }));
    const lib = path.join(path.dirname(x), '..');
    return { cmd: ['python3', '-I', '-c', `import sys; sys.path.insert(0, ${JSON.stringify(lib)}); from wsgidav.server.server_cli import run; run()`, '--config', f], home: '' };
  },
  apache(dir, port, at) {
    const x = find('apache2'), mods = x && beside(x, '../lib/apache2/modules'), pw = find('htpasswd');
    if (!mods || !pw) return null;
    spawnSync(pw, ['-bcB', path.join(at, 'users'), USER, PASS], { env });
    fs.writeFileSync(path.join(at, 'httpd.conf'), [`ServerRoot "${at}"`, `Listen 127.0.0.1:${port}`, 'ServerName localhost', `PidFile "${at}/pid"`, `ErrorLog "${at}/error.log"`, `DefaultRuntimeDir "${at}"`, `Mutex file:${at}`, `DocumentRoot "${at}"`,
      ...['mpm_event', 'authn_core', 'authn_file', 'authz_core', 'authz_user', 'auth_basic', 'alias', 'dav', 'dav_fs'].map(m => `LoadModule ${m}_module "${mods}/mod_${m}.so"`),
      `DavLockDB "${at}/lock"`, `Alias /dav "${dir}"`, `<Directory "${dir}">`, 'Dav On', 'AuthType Basic', 'AuthName files', `AuthUserFile "${at}/users"`, 'Require valid-user', '</Directory>', ''].join('\n'));
    const cmd = [x, '-f', path.join(at, 'httpd.conf'), '-DFOREGROUND'];
    // 它不肯以 root 干活；样片放在只有 root 进得去的地方时，换成 nobody、只留「能读」这一样权限
    if (root) {
      const s = find('setpriv');
      if (!s) return null;
      spawnSync('chown', ['-R', '65534:65534', at]);
      cmd.unshift(s, '--reuid', '65534', '--regid', '65534', '--clear-groups', '--inh-caps', '+dac_read_search', '--ambient-caps', '+dac_read_search');
    }
    return { cmd, home: '/dav' };
  },
  nginx(dir, port, at) {
    const x = find('nginx'), mod = x && [beside(x, '../lib/nginx/modules/ngx_http_dav_ext_module.so'), '/usr/lib/nginx/modules/ngx_http_dav_ext_module.so'].find(f => f && fs.existsSync(f));
    if (!mod) return null;
    // 明文口令写成 {PLAIN}：编的假口令，只在这一会儿用
    fs.writeFileSync(path.join(at, 'users'), `${USER}:{PLAIN}${PASS}\n`);
    fs.writeFileSync(path.join(at, 'nginx.conf'), `load_module ${mod};\n${root ? 'user root;\n' : ''}daemon off; master_process off; pid ${at}/pid; error_log ${at}/error.log;\nevents { worker_connections 64; }\n`
      + `http { access_log off; client_body_temp_path ${at}/a; proxy_temp_path ${at}/b; fastcgi_temp_path ${at}/c; uwsgi_temp_path ${at}/d; scgi_temp_path ${at}/e;\n`
      + `server { listen 127.0.0.1:${port}; location /dav/ { alias ${dir}/; dav_ext_methods PROPFIND OPTIONS; auth_basic files; auth_basic_user_file ${at}/users; } } }\n`);
    return { cmd: [x, '-p', at, '-e', path.join(at, 'error.log'), '-c', path.join(at, 'nginx.conf')], home: '/dav' };
  },
  lighttpd(dir, port, at) {
    const x = find('lighttpd'), mods = x && [beside(x, '../lib/lighttpd'), '/usr/lib/lighttpd'].find(d => d && fs.existsSync(path.join(d, 'mod_webdav.so')));
    if (!mods) return null;
    fs.writeFileSync(path.join(at, 'users'), `${USER}:${PASS}\n`);
    fs.writeFileSync(path.join(at, 'lighttpd.conf'), `server.modules = ("mod_auth", "mod_authn_file", "mod_alias", "mod_webdav")\nserver.document-root = "${at}"\nserver.bind = "127.0.0.1"\nserver.port = ${port}\nserver.errorlog = "${at}/error.log"\n`
      + `alias.url = ("/dav" => "${dir}")\nauth.backend = "plain"\nauth.backend.plain.userfile = "${at}/users"\nauth.require = ("/dav" => ("method" => "basic", "realm" => "files", "require" => "valid-user"))\n`
      + `$HTTP["url"] =~ "^/dav($|/)" { webdav.activate = "enable"\nwebdav.is-readonly = "enable" }\n`);
    return { cmd: [x, '-D', '-m', mods, '-f', path.join(at, 'lighttpd.conf')], home: '/dav' };
  },
};

async function serve(name, dir) {
  const at = path.join(DIR, `${name}-${path.basename(dir)}`), port = await freePort();
  fs.rmSync(at, { recursive: true, force: true });
  fs.mkdirSync(at, { recursive: true });
  const s = SERVERS[name](dir, port, at);
  if (!s) return null;
  const log = fs.openSync(path.join(at, 'out.log'), 'w');
  const p = spawn(s.cmd[0], s.cmd.slice(1), { env, stdio: ['ignore', log, log], cwd: at });
  started.push(p);
  p.on('error', () => {});
  for (let i = 0; i < 100 && p.exitCode === null && !p.signalCode; i++) {
    if (await ask(port, 'OPTIONS', s.home + '/')) return { port, home: s.home, stop: () => stop(p) };
    await new Promise(r => setTimeout(r, 100));
  }
  ok(false, `${name}：起不来`, fs.readFileSync(path.join(at, 'out.log'), 'utf8').slice(-600));
  await stop(p);
  return null;
}
/** 只停自己起的那一个 */
const stop = p => new Promise(done => {
  if (p.exitCode !== null || p.signalCode) return done();
  const t = setTimeout(() => p.kill('SIGKILL'), 4000);
  p.once('exit', () => { clearTimeout(t); done(); });
  p.kill('SIGTERM');
});
process.on('exit', () => started.forEach(p => { if (p.exitCode === null && !p.signalCode) p.kill('SIGKILL'); }));

const names = Object.keys(SERVERS), expect = plant();
let live = 0;
for (const name of names) {
  if (RECORD) {
    const s = await serve(name, SAMPLE);
    if (!s) continue;
    const r = await ask(s.port, 'PROPFIND', encodeURI(s.home + '/影视/'), { Depth: '1', 'Content-Type': 'application/xml', Authorization: 'Basic ' + Buffer.from(`${USER}:${PASS}`).toString('base64') },
      '<?xml version="1.0" encoding="utf-8"?><D:propfind xmlns:D="DAV:"><D:prop><D:resourcetype/><D:getcontentlength/><D:getlastmodified/></D:prop></D:propfind>');
    await s.stop();
    ok(r?.status === 207, `${name}：录下来了`, r?.status);
    if (r?.status === 207) fs.writeFileSync(path.join(DATA, 'fixtures', name + '.xml'), r.body);
    continue;
  }
  const s = await serve(name, LIVE);
  if (!s) { console.log(`${name}：没有，跳过`); continue; }
  live++;
  take(await new Promise(done => {
    const p = spawn(exe, ['live', `http://127.0.0.1:${s.port}${s.home}`, USER, PASS, expect], { env: { ...process.env, NO_PROXY: '127.0.0.1', no_proxy: '127.0.0.1' }, stdio: ['ignore', 'pipe', 'inherit'] });
    let out = '';
    p.stdout.on('data', d => out += d);
    p.on('close', () => done(out));
  }), name);
  await s.stop();
}
if (!RECORD) console.log(`真的服务器 ${live} 种`);
finish();
