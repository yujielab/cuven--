#!/usr/bin/env python3
"""customer@cuven.us 的自动回信：Worker cuven-mail（mail/worker.js）。每一步单独跑，哪一步不对就停在那里：

  python3 -I mail/deploy.py check     只看线上：Worker 在不在、这个地址的信现在直接转走还是先到 Worker
  python3 -I mail/deploy.py up        传上去（第一次会带上 Durable Object）。这时信还是照旧直接转，什么都没变
  python3 -I mail/deploy.py try       在真域名上试一封（要十来分钟）：临时开两个试的地址，自己寄一封，看转了没有、回了没有，试完就拆
  python3 -I mail/deploy.py on        这个地址的信改成先到 Worker
  python3 -I mail/deploy.py off       改回直接转，和以前一样

转给谁（机密 OWNER）是主人的私人地址：up 从现在那条转发规则里取，直接放进 Worker 的机密里，不打印、不落盘、不进仓库。
off 时要知道转回给谁：Worker 上另记着它的指纹（OWNER_MARK），拿账号里验证过的收信地址一个个比，对上的就是。
要的令牌权限：Workers Scripts、Email Routing Rules、Email Routing Addresses、Email Sending 都要 Edit。云端会话里代理会换成保存好的令牌。"""
import base64, hashlib, json, os, secrets, ssl, sys, time, uuid, urllib.error, urllib.request

ACCOUNT = os.environ.get('CLOUDFLARE_ACCOUNT_ID', '1a7818b1554ecbeefec7301f1c1bf8d9')
ZONE = os.environ.get('CLOUDFLARE_ZONE_ID', 'd0c1d7ffa408082bbfc70b35a8f81b97')     # cuven.us
SCRIPT, BOX, TAG = 'cuven-mail', 'customer@cuven.us', 'v1'
TOKEN = os.environ.get('CLOUDFLARE_API_TOKEN', 'proxy-injected')
API = 'https://api.cloudflare.com/client/v4'
here = os.path.dirname(os.path.abspath(__file__))
cafile = os.environ.get('SSL_CERT_FILE') or ('/root/.ccr/ca-bundle.crt' if os.path.exists('/root/.ccr/ca-bundle.crt') else None)
ctx = ssl.create_default_context(cafile=cafile)


def call(method, path, body=None, ctype='application/json'):
    data = None if body is None else (body if isinstance(body, bytes) else json.dumps(body).encode())
    req = urllib.request.Request(API + path, data=data, method=method, headers={'Authorization': f'Bearer {TOKEN}', 'User-Agent': 'deploy', **({'Content-Type': ctype} if data is not None else {})})
    try:
        return json.load(urllib.request.urlopen(req, context=ctx, timeout=60))
    except urllib.error.HTTPError as e:
        try: return json.load(e)
        except Exception: return {'success': False, 'errors': [{'code': e.code, 'message': e.reason}]}


def need(r, what):
    if not r.get('success'): sys.exit(f'{what}没成：' + json.dumps([{k: x.get(k) for k in ('code', 'message')} for x in r.get('errors') or []], ensure_ascii=False)[:500])
    return r.get('result')


def mark(address): return hashlib.sha256(('cuven-mail:' + address.strip().lower()).encode()).hexdigest()


def rules():
    out, page = [], 1
    while True:
        got = need(call('GET', f'/zones/{ZONE}/email/routing/rules?per_page=50&page={page}'), '看转发规则') or []
        out += got
        if len(got) < 50: return out
        page += 1


def rule(address):
    hit = [r for r in rules() if any(m.get('field') == 'to' and m.get('value', '').lower() == address for m in r.get('matchers', []))]
    if len(hit) != 1: sys.exit(f'{address} 的规则有 {len(hit)} 条，不敢动')
    return hit[0]


def settings():
    r = call('GET', f'/accounts/{ACCOUNT}/workers/scripts/{SCRIPT}/settings')
    return r['result'] if r.get('success') else None


def upload(owner=None, probe=''):
    """owner：头一次带上；以后留着线上的。probe：试的时候准许这个自己域名里的地址收到回信"""
    s = settings(); names = {b['name'] for b in (s or {}).get('bindings', [])}
    if not owner and 'OWNER' not in names: sys.exit('线上没有 OWNER，这一次也没带：不传')
    old = next((b['text'] for b in (s or {}).get('bindings', []) if b['name'] == 'OWNER_MARK'), '')
    meta = {'main_module': 'worker.js', 'compatibility_date': '2026-12-01', 'keep_bindings': ['secret_text'],
            'bindings': [{'type': 'durable_object_namespace', 'name': 'ONCE', 'class_name': 'Once'}, {'type': 'plain_text', 'name': 'OWNER_MARK', 'text': mark(owner) if owner else old},
                         *([{'type': 'secret_text', 'name': 'OWNER', 'text': owner}] if owner else []), *([{'type': 'plain_text', 'name': 'PROBE', 'text': probe}] if probe else [])],
            # 每封信的来往地址不记进日志：只留程序自己写的那一行（回了、为什么不回）
            'observability': {'enabled': True, 'logs': {'enabled': True, 'invocation_logs': False}}}
    # 建过 Once 没有：设置里不回这个记号，要看脚本的列表。建过了还带着，会被拒
    tag = next((x.get('migration_tag') for x in need(call('GET', f'/accounts/{ACCOUNT}/workers/scripts'), '看脚本') if x['id'] == SCRIPT), None)
    if tag != TAG: meta['migrations'] = {'new_tag': TAG, 'new_sqlite_classes': ['Once']}
    b = uuid.uuid4().hex; o = b''.join(f'--{b}\r\nContent-Disposition: form-data; name="{n}"; filename="{f}"\r\nContent-Type: {ct}\r\n\r\n'.encode() + c + b'\r\n' for n, f, ct, c in (('metadata', 'metadata.json', 'application/json', json.dumps(meta).encode()), ('worker.js', 'worker.js', 'application/javascript+module', open(os.path.join(here, 'worker.js'), 'rb').read()))) + f'--{b}--\r\n'.encode()
    need(call('PUT', f'/accounts/{ACCOUNT}/workers/scripts/{SCRIPT}', o, f'multipart/form-data; boundary={b}'), '传上去')
    names = {x['name'] for x in (settings() or {}).get('bindings', [])}
    if not {'OWNER', 'ONCE', 'OWNER_MARK'} <= names: sys.exit(f'传上去了，可绑定不全：{sorted(names)}')


def point(r, action):
    return need(call('PUT', f'/zones/{ZONE}/email/routing/rules/{r["id"]}', {'actions': [action], 'matchers': r['matchers'], 'enabled': True, 'name': r.get('name') or '', 'priority': r.get('priority') or 0}), '改规则')


def state():
    s, r = settings(), rule(BOX); a = r['actions'][0]
    print('Worker', '在' if s else '还没有', sorted(b['name'] for b in s['bindings']) if s else '', '·', BOX, '现在', f'先到 {a["value"][0]}' if a['type'] == 'worker' else '直接转给收信的人' if a['type'] == 'forward' else a['type'], '（开着）' if r.get('enabled') else '（关着）')
    return s, r


def logs(since):
    """程序自己写的那几行"""
    r = call('POST', f'/accounts/{ACCOUNT}/workers/observability/telemetry/query', {'queryId': 'cuven-mail', 'timeframe': {'from': since, 'to': int(time.time() * 1000)}, 'view': 'events', 'limit': 20, 'parameters': {'datasets': ['cloudflare-workers'], 'filters': [{'key': '$metadata.service', 'operation': 'eq', 'type': 'string', 'value': SCRIPT}]}})
    ev = ((r.get('result') or {}).get('events') or {}).get('events') or []
    return [e.get('source', {}).get('message') if isinstance(e.get('source'), dict) else str(e.get('source')) for e in ev] if r.get('success') else r.get('errors')


def main():
    op = sys.argv[1] if len(sys.argv) == 2 else ''
    if op == 'check': state()
    elif op == 'up':
        s, r = state(); a = r['actions'][0]
        upload(a['value'][0] if a['type'] == 'forward' else None); print('传上去了。信还是照旧走，要改用 on'); state()
    elif op == 'try':
        tag = secrets.token_hex(4); a, b = f'probe-{tag}-a@cuven.us', f'probe-{tag}-b@cuven.us'; made = []; since = int(time.time() * 1000) - 5000
        try:
            upload(probe=a)
            for to, act in ((a, {'type': 'drop'}), (b, {'type': 'worker', 'value': [SCRIPT]})): made.append(need(call('POST', f'/zones/{ZONE}/email/routing/rules', {'actions': [act], 'matchers': [{'type': 'literal', 'field': 'to', 'value': to}], 'enabled': True, 'name': 'cuven-mail 自测，用完就删', 'priority': 0}), '开试的地址')['id'])
            print('等十分钟：新地址要过几分钟才在各处生效，寄早了会退回来（550 routing_unknown_address）', flush=True); time.sleep(600)
            r = need(call('POST', f'/accounts/{ACCOUNT}/email/sending/send', {'from': a, 'to': b, 'subject': '自动回信自测（不用理会）', 'text': '这是上线以前自己寄的一封，看看自动回信通不通。不用理会。'}), '寄出去'); print('寄了', {k: len(v) if isinstance(v, list) else v for k, v in (r or {}).items() if k != 'message_id'})
            for _ in range(22):     # 最多等三分钟：信可能在路上排队，记录也出得慢
                time.sleep(8); l = logs(since)
                if l: break
            print('Worker 说：', l)
        finally:
            for i in made: call('DELETE', f'/zones/{ZONE}/email/routing/rules/{i}')
            upload(); left = [m['value'] for r in rules() for m in r.get('matchers', []) if str(m.get('value', '')).startswith('probe-')]; print('试的地址拆了', '' if not left else f'还剩 {left}')
        state()
    elif op == 'on':
        s, r = state()
        if not s or not {'OWNER', 'ONCE'} <= {b['name'] for b in s['bindings']}: sys.exit('Worker 还没传好：先 up')
        if any(b['name'] == 'PROBE' for b in s['bindings']): sys.exit('还留着自测的口子：再 up 一次')
        if r['actions'][0]['type'] == 'forward' and mark(r['actions'][0]['value'][0]) != next(b['text'] for b in s['bindings'] if b['name'] == 'OWNER_MARK'): sys.exit('规则里转给的人和 Worker 里记的不是同一个：再 up 一次')
        point(r, {'type': 'worker', 'value': [SCRIPT]}); state()
    elif op == 'off':
        s, r = state(); m = next((b['text'] for b in (s or {}).get('bindings', []) if b['name'] == 'OWNER_MARK'), None)
        to = [x['email'] for x in need(call('GET', f'/accounts/{ACCOUNT}/email/routing/addresses?per_page=50'), '看收信地址') if x.get('verified') and mark(x['email']) == m]
        if len(to) != 1: sys.exit('找不到原来转给谁：到 Cloudflare 后台 › Email Routing 手工改')
        point(r, {'type': 'forward', 'value': to}); state()
    else: sys.exit(__doc__)


if __name__ == '__main__': main()
