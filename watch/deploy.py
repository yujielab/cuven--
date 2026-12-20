"""发布「一起看」的房间服务：Worker cuven-watch（watch/worker.js），绑到 watch.cuven.us。

    CLOUDFLARE_API_TOKEN=… python3 watch/deploy.py            # 发布（第一次会带上 Durable Object 的迁移、绑上域名）
    CLOUDFLARE_API_TOKEN=… python3 watch/deploy.py --check    # 只看线上的状态，不改

· 绑定：WATCH（Durable Object，类 WatchRoom，SQLite 存储，每个房间一个）；INBOX（类 WatchInbox，每个账户一个收件箱，@ 邀请实时送到）；
  SECURITY（服务绑定到 cuven-security：/v1/me 认人、/v1/watch/invite 认被邀请的人并发邮件）。
· 房间服务不碰口令和令牌签名，只把客户端的令牌、User-Agent、IP 原样转给账户服务问「这是谁」。
  机密只有后台测试用的 WATCH_ADMIN_KEY（在 Cloudflare 上设，和账户服务那边同一个值）：发布时原样留着（keep_bindings），不写在这里。
· 迁移：v1 新建 WatchRoom，v2 新建 WatchInbox。线上是 v1 就带上 v1 → v2；什么都没有就一次建两个；已经是 v2 只换代码。
  线上是别的标签说明有人动过，停下来不发。
· 发布后把 watch.cuven.us 指到这个 Worker（Workers 自定义域名；已经指好了就跳过）。
要的令牌权限：Workers Scripts – Edit；绑域名还要 cuven.us 这个区的 Workers Routes – Edit 和 DNS – Edit。云端会话里代理会换成保存好的令牌。
"""
import json, os, ssl, sys, uuid, urllib.error, urllib.request

ACCOUNT = os.environ.get('CLOUDFLARE_ACCOUNT_ID', '1a7818b1554ecbeefec7301f1c1bf8d9')
ZONE = os.environ.get('CLOUDFLARE_ZONE_ID', 'd0c1d7ffa408082bbfc70b35a8f81b97')     # cuven.us
SCRIPT = os.environ.get('CUVEN_WATCH_SCRIPT', 'cuven-watch')
HOST = 'watch.cuven.us'
TAG = 'v2'
TOKEN = os.environ.get('CLOUDFLARE_API_TOKEN', 'proxy-injected')
API = 'https://api.cloudflare.com/client/v4'
here = os.path.dirname(os.path.abspath(__file__))
cafile = os.environ.get('SSL_CERT_FILE') or ('/root/.ccr/ca-bundle.crt' if os.path.exists('/root/.ccr/ca-bundle.crt') else None)
ctx = ssl.create_default_context(cafile=cafile)


def call(method, path, body=None, ctype='application/json'):
    data = None if body is None else (body if isinstance(body, bytes) else json.dumps(body).encode())
    headers = {'Authorization': f'Bearer {TOKEN}'}
    if data is not None:
        headers['Content-Type'] = ctype
    req = urllib.request.Request(API + path, data=data, method=method, headers=headers)
    try:
        return json.load(urllib.request.urlopen(req, context=ctx, timeout=120))
    except urllib.error.HTTPError as e:
        try:
            return json.load(e)
        except Exception:
            return {'success': False, 'errors': [{'code': e.code, 'message': e.reason}]}


def live_script():
    r = call('GET', f'/accounts/{ACCOUNT}/workers/scripts')
    if not r.get('success'):
        sys.exit(f'读不到 Worker 列表：{r.get("errors")}')
    return next((s for s in r.get('result') or [] if s.get('id') == SCRIPT), None)


def live_domain():
    r = call('GET', f'/accounts/{ACCOUNT}/workers/domains?hostname={HOST}')
    return next((d for d in r.get('result') or [] if d.get('hostname') == HOST), None) if r.get('success') else None


live = live_script()
tag = (live or {}).get('migration_tag')
domain = live_domain()
print(f'线上：{"有" if live else "没有"} {SCRIPT}（迁移标签 {tag or "无"}）；{HOST} {"→ " + domain.get("service", "?") if domain else "还没绑"}')
if '--check' in sys.argv:
    sys.exit(0)
if tag not in (None, 'v1', TAG):
    sys.exit(f'线上的迁移标签是 {tag}，不是这个脚本认识的（v1 / {TAG}）：先弄清楚谁改过，再改脚本里的迁移')

meta = {
    'main_module': 'worker.js',
    'compatibility_date': '2026-12-01',
    'bindings': [
        {'type': 'durable_object_namespace', 'name': 'WATCH', 'class_name': 'WatchRoom'},
        {'type': 'durable_object_namespace', 'name': 'INBOX', 'class_name': 'WatchInbox'},
        {'type': 'service', 'name': 'SECURITY', 'service': 'cuven-security'},
    ],
    'observability': {'enabled': True},
    # 机密（后台测试用的 WATCH_ADMIN_KEY）不写在这里：照旧留着线上那一份，不会因为重新发布被冲掉
    'keep_bindings': ['secret_text'],
}
if tag is None:
    meta['migrations'] = {'new_tag': TAG, 'new_sqlite_classes': ['WatchRoom', 'WatchInbox']}
elif tag == 'v1':
    meta['migrations'] = {'old_tag': 'v1', 'new_tag': TAG, 'new_sqlite_classes': ['WatchInbox']}

parts = [
    ('metadata', 'metadata.json', 'application/json', json.dumps(meta).encode()),
    ('worker.js', 'worker.js', 'application/javascript+module', open(os.path.join(here, 'worker.js'), 'rb').read()),
]
b = uuid.uuid4().hex
body = b''.join(f'--{b}\r\nContent-Disposition: form-data; name="{n}"; filename="{f}"\r\nContent-Type: {ct}\r\n\r\n'.encode() + d + b'\r\n'
                for n, f, ct, d in parts) + f'--{b}--\r\n'.encode()
r = call('PUT', f'/accounts/{ACCOUNT}/workers/scripts/{SCRIPT}', body, f'multipart/form-data; boundary={b}')
print('发布', '成功' if r.get('success') else '失败', r.get('errors') or '', f'（{len(body) // 1024} KB{"，带迁移 " + (tag or "无") + " → " + TAG if tag != TAG else ""}）')
if not r.get('success'):
    sys.exit(1)

if domain and domain.get('service') == SCRIPT:
    print(f'{HOST} 已经指到 {SCRIPT}')
else:
    d = call('PUT', f'/accounts/{ACCOUNT}/workers/domains',
             {'hostname': HOST, 'service': SCRIPT, 'zone_id': ZONE, 'environment': 'production'})
    print(f'绑定 {HOST}', '成功' if d.get('success') else '失败', d.get('errors') or '')
    if not d.get('success'):
        sys.exit(1)
