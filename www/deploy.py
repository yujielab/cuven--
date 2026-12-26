#!/usr/bin/env python3
"""介绍页（www.cuven.us，Worker cuven-www）上线。每一步单独跑：

  python3 -I www/deploy.py check                看线上：域名现在给谁、桶里齐不齐、搜索引擎进不进得来
  python3 -I www/deploy.py media <文件夹>         把片子和图片传进 R2 桶 cuven-www（没有桶就建；一样的跳过）
  python3 -I www/deploy.py put                  拼好页面、传 Worker；还没接上域名时开着 workers.dev 的试看地址
  python3 -I www/deploy.py live                 www.cuven.us 和 cuven.us 换成它（cuven.us 只管跳到 www），关掉试看地址
  python3 -I www/deploy.py back                 www.cuven.us 换回以前的网页播放器（Worker steam，一直留着没动）
  python3 -I www/deploy.py search [文件夹]        防火墙给搜索引擎放行（只放 www.cuven.us；原来的规则存进文件夹），再告诉 IndexNow 这一路的搜索引擎有新页面

令牌读环境变量 CLOUDFLARE_API_TOKEN（云端会话里由代理加上，不用设）。"""
import concurrent.futures, hashlib, json, os, re, secrets, ssl, subprocess, sys, tempfile, time, urllib.error, urllib.parse, urllib.request, uuid

ACCOUNT = os.environ.get('CF_ACCOUNT', '1a7818b1554ecbeefec7301f1c1bf8d9'); ZONE = os.environ.get('CF_ZONE', 'd0c1d7ffa408082bbfc70b35a8f81b97'); TOKEN = os.environ.get('CLOUDFLARE_API_TOKEN', 'proxy-injected')
NAME, BUCKET, WWW, BARE, OLD = 'cuven-www', 'cuven-www', 'www.cuven.us', 'cuven.us', 'steam'
HERE = os.path.dirname(os.path.abspath(__file__)); API = 'https://api.cloudflare.com/client/v4'
CA = os.environ.get('SSL_CERT_FILE') or next((p for p in ('/root/.ccr/ca-bundle.crt',) if os.path.exists(p)), None); CTX = ssl.create_default_context(cafile=CA)
UA = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.1 Safari/605.1.15'
KIND = {'mp4': 'video/mp4', 'm4s': 'video/mp4', 'm3u8': 'application/vnd.apple.mpegurl', 'webp': 'image/webp', 'jpg': 'image/jpeg', 'png': 'image/png', 'svg': 'image/svg+xml'}
# 防火墙那条规则里挡着的几家搜索引擎：只在 www.cuven.us 上放行，AI 爬虫照旧挡着
SEEKERS = ('Googlebot', 'bingbot', 'Baiduspider', 'Applebot')


class Stay(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a): return None


def http(method, url, body=None, headers=None, wait=300):
    o = urllib.request.build_opener(urllib.request.HTTPSHandler(context=CTX), Stay)
    try:
        with o.open(urllib.request.Request(url, data=body, method=method, headers=headers or {}), timeout=wait) as r: return r.status, {k.lower(): v for k, v in r.headers.items()}, r.read()
    except urllib.error.HTTPError as e: return e.code, {k.lower(): v for k, v in e.headers.items()}, e.read()


def api(method, path, body=None, ctype='application/json', may=()):
    data = None if body is None else body if isinstance(body, bytes) else json.dumps(body).encode()
    st, _, b = http(method, API + path, data, {'Authorization': f'Bearer {TOKEN}', 'User-Agent': 'deploy', **({'Content-Type': ctype} if data is not None else {})})
    try: r = json.loads(b)
    except ValueError: r = {}
    if st in may: return None
    if not r.get('success'): sys.exit(f'Cloudflare 没答应（{method} {path.split("?")[0]} {st}）：' + json.dumps(r.get('errors') or b[:300].decode('utf-8', 'replace'), ensure_ascii=False)[:700])
    return r['result']


A = f'/accounts/{ACCOUNT}'; W = f'{A}/workers/scripts/{NAME}'; Z = f'/zones/{ZONE}'


def node(code): return subprocess.run(['node', '--input-type=module', '-e', code], cwd=HERE, check=True, capture_output=True, text=True).stdout
def wants(): return json.loads(node("import {wants} from './build.mjs'; console.log(JSON.stringify(wants()))"))


def boxed():
    """桶里有什么：名字 → (大小, md5)"""
    out, cur = {}, ''
    while True:
        st, _, b = http('GET', f'{API}{A}/r2/buckets/{BUCKET}/objects?per_page=1000' + (f'&cursor={urllib.parse.quote(cur)}' if cur else ''), headers={'Authorization': f'Bearer {TOKEN}', 'User-Agent': 'deploy'})
        if st == 404: return None
        r = json.loads(b); out.update({o['key']: (int(o['size']), o['etag'].strip('"')) for o in r['result']}); cur = (r.get('result_info') or {}).get('cursor') or ''
        if not cur: return out


def domains(): return {d['hostname']: d for d in api('GET', f'{A}/workers/domains') if d['hostname'] in (WWW, BARE)}


def look(base='https://' + WWW):
    st, h, b = http('GET', base + '/', headers={'User-Agent': UA, 'Accept': 'text/html'}); t = b.decode('utf-8', 'replace')
    part = http('GET', base + '/clip/duo.mp4', headers={'User-Agent': UA, 'Range': 'bytes=0-1'}); hls = http('GET', base + '/film/max-45/master.m3u8', headers={'User-Agent': UA})
    return {'首页': st, '是新页面': '<svg class="mark"' in t and 'data-scene="hero"' in t, '视频分段取': (part[0], len(part[2]), part[1].get('content-range')), '影片清单': (hls[0], hls[2][:7] == b'#EXTM3U'), '影片页': http('GET', base + '/films/max', headers={'User-Agent': UA})[0], '没有的地址': http('GET', base + '/nope', headers={'User-Agent': UA})[0]}


def seen(host=WWW):
    """换成搜索引擎的样子去看：放行了是 200，被挡是 403"""
    out = {}
    for n, ua in {'Google': 'Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)', '必应': 'Mozilla/5.0 (compatible; bingbot/2.0; +http://www.bing.com/bingbot.htm)', '百度': 'Mozilla/5.0 (compatible; Baiduspider/2.0; +http://www.baidu.com/search/spider.html)', '某个 AI 爬虫': 'Mozilla/5.0 (compatible; PerplexityBot/1.0)'}.items(): out[n] = http('GET', f'https://{host}/', headers={'User-Agent': ua, 'Accept': 'text/html'})[0]
    return out


def media(folder):
    have = boxed()
    if have is None: api('POST', f'{A}/r2/buckets', {'name': BUCKET, 'locationHint': 'apac'}); print('建了桶', BUCKET); have = {}
    todo = []
    for d, _, fs in os.walk(folder):
        for f in fs:
            p = os.path.join(d, f); k = os.path.relpath(p, folder).replace(os.sep, '/'); b = open(p, 'rb').read()
            if have.get(k) != (len(b), hashlib.md5(b).hexdigest()): todo.append((k, p))
    def up(x):
        k, p = x; b = open(p, 'rb').read(); ct = KIND[k.rsplit('.', 1)[1]]
        for i in range(4):
            st, _, r = http('PUT', f'{API}{A}/r2/buckets/{BUCKET}/objects/{urllib.parse.quote(k)}', b, {'Authorization': f'Bearer {TOKEN}', 'User-Agent': 'deploy', 'Content-Type': ct})
            if st == 200: return k, len(b)
            time.sleep(2 * 2 ** i)
        sys.exit(f'{k} 传不上去（{st}）{r[:200]}')
    with concurrent.futures.ThreadPoolExecutor(4) as ex:
        for k, n in ex.map(up, sorted(todo)): print(f'  {k}  {n / 1e6:.2f} MB')
    have = boxed(); lost = [w for w in wants() if w not in have]
    print(f'传了 {len(todo)} 个，桶里一共 {len(have)} 个、{sum(n for n, _ in have.values()) / 1e6:.0f} MB；页面要的' + ('都在' if not lost else '还缺：' + '、'.join(lost)))


def put():
    have = boxed() or {}; lost = [w for w in wants() if w not in have]
    if lost: sys.exit('桶里还缺：' + '、'.join(lost))
    with tempfile.TemporaryDirectory() as d:
        node(f"import {{build}} from './build.mjs'; import fs from 'node:fs'; for (const [f, s] of Object.entries(build())) fs.writeFileSync({json.dumps(d)} + '/' + f, s)")
        files = {f: open(os.path.join(d, f), 'rb').read() for f in sorted(os.listdir(d))}
    s = api('GET', W + '/settings', may=(404,)); key = next((b['text'] for b in (s or {}).get('bindings', []) if b['name'] == 'INDEXNOW'), None) or secrets.token_hex(16)
    meta = {'main_module': 'worker.js', 'compatibility_date': '2026-12-01', 'bindings': [{'type': 'r2_bucket', 'name': 'MEDIA', 'bucket_name': BUCKET}, {'type': 'plain_text', 'name': 'INDEXNOW', 'text': key}], 'observability': {'enabled': True}}
    bd = 'cuven' + uuid.uuid4().hex; o = [f'--{bd}\r\nContent-Disposition: form-data; name="metadata"\r\nContent-Type: application/json\r\n\r\n'.encode(), json.dumps(meta).encode(), b'\r\n']
    for n, b in files.items(): o += [f'--{bd}\r\nContent-Disposition: form-data; name="{n}"; filename="{n}"\r\nContent-Type: {"application/javascript+module" if n == "worker.js" else "text/plain"}\r\n\r\n'.encode(), b, b'\r\n']
    api('PUT', W, b''.join(o) + f'--{bd}--\r\n'.encode(), f'multipart/form-data; boundary={bd}')
    on = domains().get(WWW, {}).get('service') == NAME; api('POST', W + '/subdomain', {'enabled': not on, 'previews_enabled': False}); time.sleep(12)
    base = 'https://' + WWW if on else f"https://{NAME}.{api('GET', A + '/workers/subdomain')['subdomain']}.workers.dev"
    print('传好了', {n: len(b) for n, b in files.items()}, '\n看', base); print(look(base))


def point(host, service):
    """把域名交给哪个 Worker。已经在别的 Worker 手上的（只认我们自己这两个）才说「换过去」，别的一概不抢"""
    now = domains().get(host, {}).get('service')
    if now == service: return
    if now not in (None, NAME, OLD): sys.exit(f'{host} 现在在 {now} 手上，没有动')
    api('PUT', f'{A}/workers/domains', {'environment': 'production', 'hostname': host, 'service': service, 'zone_id': ZONE, **({'override_existing_origin': True} if now else {})})


def live():
    if api('GET', W + '/settings', may=(404,)) is None: sys.exit('还没有传过：先 put')
    print('以前', {h: d['service'] for h, d in domains().items()}); point(WWW, NAME); point(BARE, NAME); time.sleep(15); api('POST', W + '/subdomain', {'enabled': False, 'previews_enabled': False})
    print('现在', {h: d['service'] for h, d in domains().items()}); print(look()); st, h, _ = http('GET', f'https://{BARE}/', headers={'User-Agent': UA}); print('不带 www 的', st, h.get('location'))


def search():
    """整个域名有一条后台「AI Crawl Control」建的规则按名字挡爬虫。旁边不能再加规则（它带的自定义回应不在这档套餐里，一动整组就不给存），
    所以就在它自己的条件后面写上例外。挡的范围不变，只是被挡的看到的是 Cloudflare 默认的 403 页"""
    r = next(x for x in api('GET', Z + '/rulesets') if x['phase'] == 'http_request_firewall_custom' and x['kind'] == 'zone')
    for x in api('GET', f"{Z}/rulesets/{r['id']}").get('rules', []):
        if x['action'] != 'block' or 'Googlebot' not in x['expression'] or WWW in x['expression']: continue
        old = os.path.join(tempfile.gettempdir() if len(sys.argv) < 3 else sys.argv[2], 'cuven-www-rule.json'); open(old, 'w', encoding='utf-8').write(json.dumps(x, ensure_ascii=False, indent=1)); print('原来那条存在', old)
        api('PATCH', f"{Z}/rulesets/{r['id']}/rules/{x['id']}", {'action': 'block', 'description': x['description'], 'enabled': x['enabled'], 'ref': x['ref'],
            'expression': f'({x["expression"]}) and not (http.host eq "{WWW}" and (' + ' or '.join(f'http.user_agent contains "{b}"' for b in SEEKERS) + '))'}); time.sleep(12)
    print('搜索引擎看到的', seen(), '\n别的子域名照旧', seen('share.cuven.us'))
    key = next(b['text'] for b in api('GET', W + '/settings')['bindings'] if b['name'] == 'INDEXNOW'); st, _, b = http('GET', f'https://{WWW}/{key}.txt', headers={'User-Agent': UA})
    if st != 200 or b.decode() != key: sys.exit('钥匙文件不对')
    st, _, b = http('POST', 'https://api.indexnow.org/indexnow', json.dumps({'host': WWW, 'key': key, 'keyLocation': f'https://{WWW}/{key}.txt', 'urlList': [f'https://{WWW}{p}' for p in ('/', '/films/max', '/films/cloud')]}).encode(), {'Content-Type': 'application/json; charset=utf-8', 'User-Agent': 'deploy'})
    print('告诉 IndexNow', st, b[:200].decode('utf-8', 'replace'))


def main():
    op, arg = (sys.argv[1:2] or [''])[0], sys.argv[2:]
    if op == 'check':
        have = boxed(); print('域名给了', {h: d['service'] for h, d in domains().items()}, '\n桶里', len(have or {}), '个，页面要的缺', [w for w in wants() if w not in (have or {})]); print(look()); print('搜索引擎看到的', seen())
    elif op == 'media' and arg: media(arg[0])
    elif op == 'put': put()
    elif op == 'live': live()
    elif op == 'back': point(WWW, OLD); time.sleep(10); print('换回去了', {h: d['service'] for h, d in domains().items()})
    elif op == 'search': search()
    else: sys.exit(__doc__)


if __name__ == '__main__': main()
