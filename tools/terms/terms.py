#!/usr/bin/env python3
"""App 里的《服务协议》从官网那一页抄来，一字不差（用户要求 2026-12-26：App 的同意页改成和官网一致）。

  python3 -I tools/terms/terms.py <官网仓库>/site/src/old/terms          抄一份，写成 ios/Cuven/Resources/Terms.json
  python3 -I tools/terms/terms.py <官网仓库>/site/src/old/terms check    只看两边一不一样，不写

那个文件夹里要有 page.html（中文，要译的句子包在 [[ ]] 里）和 en.json。缺一句译文、多出一种没见过的标签，都停下来说清楚。
协议改了一版：重抄一份，把 PrivacyGate.terms 换成新的日期、version 也换一个新的（App 会请每个人重新看、重新勾一次）。版本号对不上，tests/ios 会说。"""
import html, json, os, re, sys
from html.parser import HTMLParser

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
OUT = os.path.join(ROOT, 'ios/Cuven/Resources/Terms.json')
SITE = 'https://www.cuven.us'
# 协议里写的还是旧地址，官网拼页时换到新家（2026-12-26 起说明都在 /policies 底下），这里一样换
MOVED = {'/terms': '/policies/terms', '/privacy': '/policies/privacy', '/trust': '/policies/trust', '/legal': '/policies/legal', '/cloud': '/policies/cloud'}


class Tree(HTMLParser):
    """[标签, 属性, 孩子]，孩子是字或者又一个这样的"""
    VOID = {'br', 'img', 'hr', 'input', 'meta', 'link', 'wbr'}

    def __init__(self, s):
        super().__init__(convert_charrefs=True)
        self.root = ['', {}, []]; self.at = [self.root]; self.feed(s); self.close()
        if len(self.at) != 1: sys.exit('标签没有配对：' + '、'.join(x[0] for x in self.at[1:]))

    def handle_starttag(self, tag, attrs):
        n = [tag, dict(attrs), []]; self.at[-1][2].append(n)
        if tag not in self.VOID: self.at.append(n)

    def handle_startendtag(self, tag, attrs): self.at[-1][2].append([tag, dict(attrs), []])

    def handle_endtag(self, tag):
        if tag in self.VOID: return
        if self.at[-1][0] != tag: sys.exit(f'标签没有配对：</{tag}>，正开着的是 <{self.at[-1][0]}>')
        self.at.pop()

    def handle_data(self, s): self.at[-1][2].append(s)


def every(node, tag, cls=None):
    for c in node[2]:
        if isinstance(c, list):
            if c[0] == tag and (cls is None or cls in c[1].get('class', '').split()): yield c
            else: yield from every(c, tag, cls)


def link(href, lang):
    """官网里的地址 → App 里点得开的；同一页里跳的（#gift）不做链接"""
    if href.startswith('#'): return None
    if href.startswith(('mailto:', 'https://')): return href
    if href.startswith('/'):
        path, mark, at = href.partition('#'); return SITE + ('' if lang == 'zh' else '/' + lang) + MOVED.get(path, path) + mark + at
    sys.exit('没见过的地址：' + href)


def runs(node, lang):
    """一段话拆成几截：t 字，b 粗体，a 链接。挨着的、一样的并起来"""
    out = []

    def walk(n, bold, to):
        for c in n[2]:
            if isinstance(c, str):
                s = re.sub(r'\s+', ' ', c)
                if not s: continue
                r = {'t': s, **({'b': True} if bold else {}), **({'a': to} if to else {})}
                if out and {k: v for k, v in out[-1].items() if k != 't'} == {k: v for k, v in r.items() if k != 't'}: out[-1]['t'] += s
                else: out.append(r)
            elif c[0] in ('b', 'strong'): walk(c, True, to)
            elif c[0] == 'a': walk(c, bold, link(c[1].get('href', ''), lang))
            elif c[0] == 'br': out.append({'t': ' ' if lang == 'en' else ''})
            elif c[0] in ('span', 'wbr'): walk(c, bold, to)
            else: sys.exit(f'没见过的标签 <{c[0]}>：先看看 App 里要怎么写')
    walk(node, False, None)
    out = [r for r in out if r['t']]
    if out: out[0]['t'] = out[0]['t'].lstrip(); out[-1]['t'] = out[-1]['t'].rstrip()
    return [r for r in out if r['t']]


def plain(node, lang): return ''.join(r['t'] for r in runs(node, lang))


def edition(page, lang, table):
    def said(m):
        if lang == 'zh': return m[1]
        if m[1] not in table: sys.exit(f'{lang} 缺这一句：{m[1][:60]}')
        return table[m[1]]
    s = re.sub(r'\[\[([\s\S]*?)\]\]', said, page)
    if '[[' in s or ']]' in s: sys.exit('[[ ]] 没有配对')
    root = Tree(s).root; date = next((plain(p, lang) for p in every(root, 'p', 'terms-date')), ''); parts = []
    for sec in every(root, 'section', 'terms-group'):
        items = []
        for div in next(every(sec, 'dl'))[2]:
            if isinstance(div, str): continue
            dt, dd = next(every(div, 'dt')), next(every(div, 'dd')); it = {'name': plain(dt, lang), 'text': []}
            for c in dd[2]:
                if isinstance(c, str):
                    if c.strip(): sys.exit('段落外面有字：' + c.strip()[:40])
                elif c[0] == 'p': it['text'].append(runs(c, lang))
                elif c[0] == 'table':
                    if it['text'] or 'rows' in it: sys.exit('表不在最前面、或者不止一张：App 里要另外排')
                    it['rows'] = [[plain(x, lang) for x in tr[2] if isinstance(x, list)] for tr in every(next(every(c, 'tbody')), 'tr')]
                    if any(len(r) != 3 for r in it['rows']): sys.exit('退款那张表不是三列了')
                else: sys.exit(f'没见过的标签 <{c[0]}>：先看看 App 里要怎么写')
            items.append(it)
        parts.append({'id': sec[1]['id'], 'title': plain(next(every(sec, 'h2')), lang), 'items': items})
    if not date or len(parts) < 10: sys.exit('没找到生效的日期，或者节数不对：官网那一页的样子变了')
    return {'date': date, 'parts': parts}


def shape(e): return [[(len(i['text']), len(i.get('rows', []))) for i in p['items']] for p in e['parts']]


def main():
    if len(sys.argv) not in (2, 3) or (len(sys.argv) == 3 and sys.argv[2] != 'check'): sys.exit(__doc__)
    at = sys.argv[1]; page = open(os.path.join(at, 'page.html'), encoding='utf-8').read(); en = json.load(open(os.path.join(at, 'en.json'), encoding='utf-8'))
    zh, eng = edition(page, 'zh', {}), edition(page, 'en', en)
    if shape(zh) != shape(eng): sys.exit('中英两份的节、条、段对不上')
    # 日期后面可能还跟着半句（「；预购的订单，自付款之时起适用」），原样带进 App
    m = re.match(r'(\d{4}) 年 (\d{1,2}) 月 (\d{1,2}) 日起生效(?:；|$)', zh['date'])
    if not m: sys.exit('认不出生效的日期：' + zh['date'])
    v = f'{m[1]}-{int(m[2]):02d}-{int(m[3]):02d}'; new = json.dumps({'v': v, 'zh': zh, 'en': eng}, ensure_ascii=False, indent=1) + '\n'
    old = open(OUT, encoding='utf-8').read() if os.path.exists(OUT) else ''
    if new == old: print('和官网一样', v)
    elif len(sys.argv) == 3: sys.exit(f'和官网不一样了：重抄一份（python3 -I tools/terms/terms.py {at}）')
    else:
        open(OUT, 'w', encoding='utf-8').write(new); print('抄好了', v, len(zh['parts']), '节', sum(len(p['items']) for p in zh['parts']), '条', len(new.encode()), '字节')


if __name__ == '__main__': main()
