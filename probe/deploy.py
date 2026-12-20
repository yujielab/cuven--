"""发布延迟探针服务：Worker cuven-probe（probe/worker.js），绑到 probe.cuven.us。

    CLOUDFLARE_API_TOKEN=… python3 probe/deploy.py            # 发布（第一次会带上 Durable Object 的迁移、绑上域名）
    CLOUDFLARE_API_TOKEN=… python3 probe/deploy.py --check    # 只看线上的状态，不改

· 绑定：PROBE（Durable Object，类 Probe，SQLite 存储；每个区域一个，用 locationHint 钉在对应机房）。
· 不碰任何机密：探针只回时间戳和自己所在的机房 colo，没有存储、没有口令。
· 迁移：v1 新建 Probe（new_sqlite_classes）。线上什么都没有就建；已经是 v1 只换代码。
  线上是别的标签说明有人动过，停下来不发。
· 发布后把 probe.cuven.us 指到这个 Worker（Workers 自定义域名；已经指好了就跳过）。
要的令牌权限：Workers Scripts – Edit；绑域名还要 cuven.us 这个区的 Workers Routes – Edit 和 DNS – Edit。云端会话里代理会换成保存好的令牌。
"""
import json, os, ssl, sys, uuid, urllib.error, urllib.request

ACCOUNT = os.environ.get('CLOUDFLARE_ACCOUNT_ID', '1a7818b1554ecbeefec7301f1c1bf8d9')
ZONE = os.environ.get('CLOUDFLARE_ZONE_ID', 'd0c1d7ffa408082bbfc70b35a8f81b97')     # cuven.us
SCRIPT = os.environ.get('CUVEN_PROBE_SCRIPT', 'cuven-probe')
HOST = 'probe.cuven.us'
TAG = 'v1'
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
if tag not in (None, TAG):
    sys.exit(f'线上的迁移标签是 {tag}，不是这个脚本认识的（{TAG}）：先弄清楚谁改过，再改脚本里的迁移')

meta = {
    'main_module': 'worker.js',
    'compatibility_date': '2026-12-01',
    'bindings': [
        {'type': 'durable_object_namespace', 'name': 'PROBE', 'class_name': 'Probe'},
    ],
    'observability': {'enabled': True},
}
if tag is None:
    meta['migrations'] = {'new_tag': TAG, 'new_sqlite_classes': ['Probe']}

parts = [
    ('metadata', 'metadata.json', 'application/json', json.dumps(meta).encode()),
    ('worker.js', 'worker.js', 'application/javascript+module', open(os.path.join(here, 'worker.js'), 'rb').read()),
]
b = uuid.uuid4().hex
body = b''.join(f'--{b}\r\nContent-Disposition: form-data; name="{n}"; filename="{f}"\r\nContent-Type: {ct}\r\n\r\n'.encode() + d + b'\r\n'
                for n, f, ct, d in parts) + f'--{b}--\r\n'.encode()
r = call('PUT', f'/accounts/{ACCOUNT}/workers/scripts/{SCRIPT}', body, f'multipart/form-data; boundary={b}')
print('发布', '成功' if r.get('success') else '失败', r.get('errors') or '', f'（{len(body) // 1024} KB{"，带迁移 无 → " + TAG if tag != TAG else ""}）')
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
