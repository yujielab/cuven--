"""发布字幕翻译服务：Worker cuven-captions（captions/worker.js），绑到 captions.cuven.us。

    CLOUDFLARE_API_TOKEN=… DEEPL_API=… python3 captions/deploy.py     # 发布（第一次会建好 Durable Object、绑上域名、存好 DeepL 的钥匙）
    CLOUDFLARE_API_TOKEN=… python3 captions/deploy.py --check          # 只看线上的状态，不改

· 绑定：AI（Workers AI，跑 Gemma 4）；SECURITY（服务绑定到 cuven-security：/v1/me 认人）；META（节目资料从哪儿问）；
  BATCH（类 CaptionBatch，一批一个）、SHOW（类 CaptionShow，一部节目一个）、METER（类 CaptionMeter，额度，整个服务一个），都是 SQLite 存储。
· 机密一个，DEEPL_KEY：环境变量 DEEPL_API 有值时这次带上去（换钥匙也是这样）；没有就照旧留着线上那一份，线上也没有的话只靠 Gemma。不打印、不落盘。
· 日志只留程序自己写的那几行（哪一步、什么错）：每次请求的地址和头不记，也不开追踪。
要的令牌权限：Workers Scripts – Edit、Workers AI – Read；绑域名还要 cuven.us 这个区的 Workers Routes – Edit 和 DNS – Edit。云端会话里代理会换成保存好的令牌。
"""
import json, os, ssl, sys, urllib.error, urllib.request, uuid

ACCOUNT = os.environ.get('CLOUDFLARE_ACCOUNT_ID', '1a7818b1554ecbeefec7301f1c1bf8d9')
ZONE = os.environ.get('CLOUDFLARE_ZONE_ID', 'd0c1d7ffa408082bbfc70b35a8f81b97')     # cuven.us
SCRIPT, HOST, TAG = 'cuven-captions', 'captions.cuven.us', 'v1'
CLASSES = ['CaptionBatch', 'CaptionShow', 'CaptionMeter']
META = 'https://stream.cuven.online'
TOKEN = os.environ.get('CLOUDFLARE_API_TOKEN', 'proxy-injected')
API = 'https://api.cloudflare.com/client/v4'
here = os.path.dirname(os.path.abspath(__file__))
cafile = os.environ.get('SSL_CERT_FILE') or ('/root/.ccr/ca-bundle.crt' if os.path.exists('/root/.ccr/ca-bundle.crt') else None)
ctx = ssl.create_default_context(cafile=cafile)


def call(method, path, body=None, ctype='application/json'):
    data = None if body is None else (body if isinstance(body, bytes) else json.dumps(body).encode())
    headers = {'Authorization': f'Bearer {TOKEN}', **({'Content-Type': ctype} if data is not None else {})}
    req = urllib.request.Request(API + path, data=data, method=method, headers=headers)
    try:
        return json.load(urllib.request.urlopen(req, context=ctx, timeout=120))
    except urllib.error.HTTPError as e:
        try:
            return json.load(e)
        except Exception:
            return {'success': False, 'errors': [{'code': e.code, 'message': e.reason}]}


def main():
    r = call('GET', f'/accounts/{ACCOUNT}/workers/scripts')
    if not r.get('success'):
        sys.exit(f'读不到 Worker 列表：{r.get("errors")}')
    live = next((s for s in r.get('result') or [] if s.get('id') == SCRIPT), None)
    tag = (live or {}).get('migration_tag')
    d = call('GET', f'/accounts/{ACCOUNT}/workers/domains?hostname={HOST}')
    domain = next((x for x in d.get('result') or [] if x.get('hostname') == HOST), None) if d.get('success') else None
    names = [s.get('name') for s in (call('GET', f'/accounts/{ACCOUNT}/workers/scripts/{SCRIPT}/secrets').get('result') or [])] if live else []
    print(f'线上：{"有" if live else "没有"} {SCRIPT}（迁移标签 {tag or "无"}）；{HOST} {"→ " + domain.get("service", "?") if domain else "还没绑"}；DEEPL_KEY {"有" if "DEEPL_KEY" in names else "没有"}')
    if '--check' in sys.argv:
        return
    if tag not in (None, TAG):
        sys.exit(f'线上的迁移标签是 {tag}，不是这个脚本认识的：先弄清楚谁改过')

    key = os.environ.get('DEEPL_API', '').strip()
    # 免费的钥匙以 :fx 结尾，用完就停；别的是按量付费的，没有上限
    if key and not key.endswith(':fx') and os.environ.get('DEEPL_PAID') != 'yes':
        sys.exit('DEEPL_API 不是免费的钥匙：用它会按字数收费，没有上限。真的要用，先问过主人，再加上 DEEPL_PAID=yes')
    meta = {
        'main_module': 'worker.js',
        'compatibility_date': '2026-12-01',
        'compatibility_flags': ['global_fetch_strictly_public'],
        'bindings': [
            {'type': 'ai', 'name': 'AI'},
            {'type': 'service', 'name': 'SECURITY', 'service': 'cuven-security'},
            {'type': 'plain_text', 'name': 'META', 'text': META},
            {'type': 'durable_object_namespace', 'name': 'BATCH', 'class_name': 'CaptionBatch'},
            {'type': 'durable_object_namespace', 'name': 'SHOW', 'class_name': 'CaptionShow'},
            {'type': 'durable_object_namespace', 'name': 'METER', 'class_name': 'CaptionMeter'},
        ] + ([{'type': 'secret_text', 'name': 'DEEPL_KEY', 'text': key}] if key else []),
        'observability': {'enabled': True, 'logs': {'enabled': True, 'invocation_logs': False}, 'traces': {'enabled': False}},
        'keep_bindings': ['secret_text'],
    }
    if tag != TAG:
        meta['migrations'] = {'new_tag': TAG, 'new_sqlite_classes': CLASSES}
    print('机密 DEEPL_KEY：', '这次带上' if key else '照旧留着' if 'DEEPL_KEY' in names else '没有（只靠 Gemma）')

    parts = [('metadata', 'metadata.json', 'application/json', json.dumps(meta).encode()),
             ('worker.js', 'worker.js', 'application/javascript+module', open(os.path.join(here, 'worker.js'), 'rb').read())]
    b = uuid.uuid4().hex
    body = b''.join(f'--{b}\r\nContent-Disposition: form-data; name="{n}"; filename="{f}"\r\nContent-Type: {ct}\r\n\r\n'.encode() + c + b'\r\n' for n, f, ct, c in parts) + f'--{b}--\r\n'.encode()
    r = call('PUT', f'/accounts/{ACCOUNT}/workers/scripts/{SCRIPT}', body, f'multipart/form-data; boundary={b}')
    print('发布', '成功' if r.get('success') else '失败', r.get('errors') or '')
    if not r.get('success'):
        sys.exit(1)
    if domain and domain.get('service') == SCRIPT:
        return print(f'{HOST} 已经指到 {SCRIPT}')
    d = call('PUT', f'/accounts/{ACCOUNT}/workers/domains', {'hostname': HOST, 'service': SCRIPT, 'zone_id': ZONE, 'environment': 'production'})
    print(f'绑定 {HOST}', '成功' if d.get('success') else '失败', d.get('errors') or '')
    if not d.get('success'):
        sys.exit(1)


if __name__ == '__main__':
    main()
