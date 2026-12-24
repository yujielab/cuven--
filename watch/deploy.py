"""发布「一起看」的房间服务：Worker cuven-watch（watch/worker.js），绑到 watch.cuven.us。

    CLOUDFLARE_API_TOKEN=… python3 watch/deploy.py            # 发布（第一次会带上 Durable Object 的迁移、绑上域名）
    CLOUDFLARE_API_TOKEN=… python3 watch/deploy.py --check    # 只看线上的状态，不改

· 绑定：WATCH（Durable Object，类 WatchRoom，SQLite 存储，每个房间一个）；INBOX（类 WatchInbox，每个账户一个收件箱，@ 邀请实时送到）；
  VAULT（类 ServerVault）、SERVERS（类 ServerIndex）、POOL（类 ServerPool）：见下面的迁移；
  SECURITY（服务绑定到 cuven-security：/v1/me 认人、/v1/watch/invite 认被邀请的人并发邮件）；KNOCK（数一数谁在猜房间码：一个网络、一个账户一分钟 30 次）。
· 房间服务不碰口令和令牌签名，只把客户端的令牌、User-Agent、IP 原样转给账户服务问「这是谁」。
  机密两个，发布时原样留着（keep_bindings），不写在这里：WATCH_ADMIN_KEY（在 Cloudflare 上设，和账户服务那边同一个值）、
  VAULT_KEY（给用户的服务器信息加密；线上没有时这个脚本当场编一个放上去，不打印）。丢了、换了，云端存着的就读不出来。
· 迁移：v1 新建 WatchRoom，v2 新建 WatchInbox，v3 新建 ServerVault（外接服务器的保管，每个账户一个）和 ServerIndex（合计），
  v4 新建 ServerPool（快速添加：一台服务器的影片列表，一台服务器的一个域名一个）。
  线上是旧的就补上差的那几个；什么都没有就一次建齐；已经是最新的（TAG）只换代码。
  加新的类：CLASSES 里添一行、TAG 往上走、绑定里加上它；线上停在哪一版都接得上。线上比这里新、或者是不认得的标签，说明有人动过，停下来不发。
· 日志只留程序自己写的（出错的那几行）：每次请求的地址和头不记，也不开追踪——影片的地址、票不留在 Cloudflare 的日志里。
· 发布后把 watch.cuven.us 指到这个 Worker（Workers 自定义域名；已经指好了就跳过）。
要的令牌权限：Workers Scripts – Edit；绑域名还要 cuven.us 这个区的 Workers Routes – Edit 和 DNS – Edit。云端会话里代理会换成保存好的令牌。
"""
import base64, json, os, secrets, ssl, sys, uuid, urllib.error, urllib.request

ACCOUNT = os.environ.get('CLOUDFLARE_ACCOUNT_ID', '1a7818b1554ecbeefec7301f1c1bf8d9')
ZONE = os.environ.get('CLOUDFLARE_ZONE_ID', 'd0c1d7ffa408082bbfc70b35a8f81b97')     # cuven.us
SCRIPT = os.environ.get('CUVEN_WATCH_SCRIPT', 'cuven-watch')
HOST = 'watch.cuven.us'
TAG = 'v4'
CLASSES = [('v1', 'WatchRoom'), ('v2', 'WatchInbox'), ('v3', 'ServerVault'), ('v3', 'ServerIndex'), ('v4', 'ServerPool')]     # 哪一版加的哪个类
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


def version(tag):
    """标签按数字比（v10 比 v4 新）"""
    return int(tag[1:])


def known(tag):
    """线上的标签接不接得上：还没有的、这里写着的哪一版"""
    return tag is None or tag in {v for v, _ in CLASSES} and version(tag) <= version(TAG)


def live_script():
    r = call('GET', f'/accounts/{ACCOUNT}/workers/scripts')
    if not r.get('success'):
        sys.exit(f'读不到 Worker 列表：{r.get("errors")}')
    return next((s for s in r.get('result') or [] if s.get('id') == SCRIPT), None)


def live_domain():
    r = call('GET', f'/accounts/{ACCOUNT}/workers/domains?hostname={HOST}')
    return next((d for d in r.get('result') or [] if d.get('hostname') == HOST), None) if r.get('success') else None


def secret_names():
    """线上有哪几个机密（只有名字）。读不到就停：不知道有没有 VAULT_KEY 时绝不能发"""
    r = call('GET', f'/accounts/{ACCOUNT}/workers/scripts/{SCRIPT}/secrets')
    if not r.get('success'):
        sys.exit(f'读不到机密的名单：{r.get("errors")}')
    return [s.get('name') for s in r.get('result') or []]


def metadata(tag, names):
    """发布带的说明。tag：线上的迁移标签；names：线上已经有的机密"""
    meta = {
        'main_module': 'worker.js',
        'compatibility_date': '2026-12-01',
        # 去用户的服务器只走公网：碰不到同一个区里别的服务。对服务绑定没有影响
        'compatibility_flags': ['global_fetch_strictly_public'],
        'bindings': [
            {'type': 'durable_object_namespace', 'name': 'WATCH', 'class_name': 'WatchRoom'},
            {'type': 'durable_object_namespace', 'name': 'INBOX', 'class_name': 'WatchInbox'},
            {'type': 'durable_object_namespace', 'name': 'VAULT', 'class_name': 'ServerVault'},
            {'type': 'durable_object_namespace', 'name': 'SERVERS', 'class_name': 'ServerIndex'},
            {'type': 'durable_object_namespace', 'name': 'POOL', 'class_name': 'ServerPool'},
            {'type': 'service', 'name': 'SECURITY', 'service': 'cuven-security'},
            # namespace_id 是自己起的编号，整个 Cloudflare 账户里不能和别的重
            {'type': 'ratelimit', 'name': 'KNOCK', 'namespace_id': '82170331', 'simple': {'limit': 30, 'period': 60}},
        ],
        'observability': {'enabled': True, 'logs': {'enabled': True, 'invocation_logs': False}, 'traces': {'enabled': False}},
        # 转发一部很大的影片时一条连接开得很久：运行时间放到最长（要 Workers 付费版）
        'limits': {'cpu_ms': 300_000},
        # 机密（WATCH_ADMIN_KEY、VAULT_KEY）照旧留着线上那一份，不会因为重新发布被冲掉
        'keep_bindings': ['secret_text'],
    }
    # 云端保管用的钥匙：线上没有才当场编一个，不打印、不落盘。已经有的绝不覆盖（盖了，存着的就全读不出来）
    if 'VAULT_KEY' not in names:
        meta['bindings'].append({'type': 'secret_text', 'name': 'VAULT_KEY', 'text': base64.b64encode(secrets.token_bytes(32)).decode()})
    if tag != TAG:
        meta['migrations'] = {'new_tag': TAG, 'new_sqlite_classes': [c for v, c in CLASSES if tag is None or version(v) > version(tag)]}
        if tag:
            meta['migrations']['old_tag'] = tag
    return meta


def main():
    live = live_script()
    tag = (live or {}).get('migration_tag')
    domain = live_domain()
    print(f'线上：{"有" if live else "没有"} {SCRIPT}（迁移标签 {tag or "无"}）；{HOST} {"→ " + domain.get("service", "?") if domain else "还没绑"}')
    if '--check' in sys.argv:
        sys.exit(0)
    if not known(tag):
        sys.exit(f'线上的迁移标签是 {tag}，不是这个脚本认识的（到 {TAG} 为止）：先弄清楚谁改过，再改脚本里的迁移')

    names = secret_names() if live else []
    meta = metadata(tag, names)
    print('机密 VAULT_KEY：', '线上已经有，留着' if 'VAULT_KEY' in names else '线上没有，这次带上一个新编的')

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


if __name__ == '__main__':
    main()
