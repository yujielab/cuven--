#!/usr/bin/env python3
"""界面文案（中文 → 英文）的工具。

App 里的界面文案在源码里写中文、包一层 L("…")，英文在 ios/Shared/L10n/L10n.en.json（见 ios/Shared/L10n.swift）。

    python3 tools/l10n/l10n.py check            每个 L("…") 在英文表里有没有、占位符对不对、有没有新出现的没包的中文
    python3 tools/l10n/l10n.py list FILE…       列出文件里含中文的字符串字面量（带编号和上下文），批量改写前看
    python3 tools/l10n/l10n.py apply DECISIONS  按决定文件把字面量包进 L()，英文写进 --out 指定的 JSON
    python3 tools/l10n/l10n.py merge JSON…      把几份英文并进英文表（同一个键两种译法的列出来）
    python3 tools/l10n/l10n.py manual-diff      改动里除了「包一层 L()」以外的部分（人工改的，拿来复查）
    python3 tools/l10n/l10n.py stale [FILE…]    L("…") 写在只算一次的地方（static let、全局、@State 初值）：换语言不会跟着变
    python3 tools/l10n/l10n.py baseline         把现在没包的中文字面量记成基线（check 以后只报新出现的）
"""
import argparse
import difflib
import hashlib
import json
import os
import re
import subprocess
import sys

sys.dont_write_bytecode = True  # 不在仓库里留 __pycache__
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from swiftlex import Lexer, CJK, line_of  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TABLE = os.path.join(ROOT, 'ios/Shared/L10n/L10n.en.json')
BASELINE = os.path.join(ROOT, 'tools/l10n/unwrapped.json')
SOURCE_DIRS = ['ios/Cuven', 'ios/Shared', 'ios/CuvenWidgets']
MARK_L, MARK_R = '\u27e6', '\u27e7'  # ⟦ ⟧

ESCAPES = {'0': '\0', '\\': '\\', 't': '\t', 'n': '\n', 'r': '\r', '"': '"', "'": "'"}


def read(path):
    with open(path, encoding='utf-8') as f:
        return f.read()


def sha(text):
    return hashlib.sha1(text.encode('utf-8')).hexdigest()[:10]


def swift_files(paths=None):
    out = []
    for root in (paths or [os.path.join(ROOT, d) for d in SOURCE_DIRS]):
        if os.path.isfile(root):
            out.append(root)
            continue
        for dp, _, fn in os.walk(root):
            for f in fn:
                if f.endswith('.swift'):
                    out.append(os.path.join(dp, f))
    return sorted(out)


def rel(path):
    return os.path.relpath(os.path.abspath(path), ROOT)


def unescape(seg, hashes):
    """字面量里的一段文字 → 运行时的字符串（Swift 的转义）"""
    if '\\' not in seg:
        return seg
    esc = '\\' + '#' * hashes
    out = []
    i = 0
    n = len(seg)
    while i < n:
        if seg.startswith(esc, i):
            j = i + len(esc)
            if j < n and seg[j] == 'u' and j + 1 < n and seg[j + 1] == '{':
                k = seg.index('}', j)
                out.append(chr(int(seg[j + 2:k], 16)))
                i = k + 1
                continue
            if j < n and seg[j] in ESCAPES:
                out.append(ESCAPES[seg[j]])
                i = j + 1
                continue
        out.append(seg[i])
        i += 1
    return ''.join(out)


def key_of(lit, src):
    """L10nKey.key：字面量原文，插值的位置是 %@"""
    if lit.multiline:
        raise ValueError('多行字符串不支持，改成单行或者手工处理')
    parts = [unescape(src[a:b], lit.hashes) for a, b in lit.segments]
    return '%@'.join(parts)


def call_before(src, pos):
    """字面量前面紧挨着的是不是 L( 或 L10n.t(：返回 'L' / 't' / None"""
    j = pos - 1
    while j >= 0 and src[j] in ' \t\n':
        j -= 1
    if j < 1 or src[j] != '(':
        return None
    head = src[max(0, j - 8):j]
    if head.endswith('L10n.t'):
        return 't'
    if head.endswith('L') and (len(head) < 2 or not (head[-2].isalnum() or head[-2] in '_.')):
        return 'L'
    return None


def context_after(src, lit):
    """L("…", "语境") 的语境；没有是 None"""
    m = re.match(r'\s*,\s*"([^"\\]*)"\s*\)', src[lit.end:lit.end + 80])
    return m.group(1) if m else None


def cjk_literals(src):
    lits = Lexer(src).run()
    return [l for l in lits if CJK.search(l.own_text(src))]


def placeholders(s):
    """英文那一句里用到的参数个数：顺序的 %@ 的个数、%N$@ 里最大的 N"""
    seq = len(re.findall(r'%@', s))
    pos = [int(x) for x in re.findall(r'%(\d)\$@', s)]
    return seq, (max(pos) if pos else 0)


def norm_en(s):
    """英文里的直引号、三个点换成排版用的那种（’ “ ” …），全表一个样"""
    s = re.sub(r"(?<=[A-Za-z0-9@])'(?=[A-Za-z])", '\u2019', s)
    s = re.sub(r"(?<=s)'(?=\s|$|[.,!?])", '\u2019', s)
    s = re.sub(r'"([^"]*)"', '\u201c\\1\u201d', s)
    return s.replace('...', '\u2026')


def unquote(s):
    """决定文件里的英文 / 键可以写成 JSON 字符串（"…"），开头结尾的空格才留得住"""
    t = s.strip()
    if len(t) >= 2 and t[0] == '"' and t[-1] == '"':
        try:
            v = json.loads(t)
            if isinstance(v, str):
                return v, True
        except ValueError:
            pass
    return t, False


def en_of(s):
    v, quoted = unquote(s)
    return v if quoted else norm_en(v)


def load_table():
    if not os.path.exists(TABLE):
        return {}
    return json.loads(read(TABLE))


def save_table(table, path=TABLE):
    with open(path, 'w', encoding='utf-8') as f:
        f.write('{\n')
        keys = sorted(table)
        for i, k in enumerate(keys):
            f.write('  ' + json.dumps(k, ensure_ascii=False) + ': ' + json.dumps(table[k], ensure_ascii=False))
            f.write(',\n' if i + 1 < len(keys) else '\n')
        f.write('}\n')


# ───────────────────────── list

DECL = re.compile(r'^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:private|fileprivate|public|internal|static|final|nonisolated|override|mutating|indirect|lazy)\s+)*'
                  r'(?:func|var|let|struct|class|enum|extension|init|case|switch|protocol|actor)\b')


def enclosing(lines, start):
    """这一段代码在哪个声明里：往上找缩进更浅的声明行（最多两层）"""
    def indent(s):
        return len(s) - len(s.lstrip(' '))
    cur = min((indent(l) for l in lines[start:start + 1] if l.strip()), default=0)
    found = []
    i = start - 1
    while i >= 0 and len(found) < 2 and cur > 0:
        l = lines[i]
        if l.strip() and indent(l) < cur:
            # 只认开了一个块的声明行（结尾是 { [ (），一行写完的局部 let 不算
            body = l.split(' //')[0].rstrip()
            if DECL.match(l) and body.endswith(('{', '[', '(')):
                found.append((i + 1, l.strip()))
            cur = indent(l)
        i -= 1
    return list(reversed(found))


def cmd_list(args):
    table = load_table()
    ctx = args.context
    for path in args.files:
        src = read(path)
        lits = cjk_literals(src)
        if not lits:
            continue
        lines = src.split('\n')
        # 在源码里插上编号标记
        marked = src
        for idx in range(len(lits) - 1, -1, -1):
            l = lits[idx]
            marked = marked[:l.start] + f'{MARK_L}{idx}{MARK_R}' + marked[l.start:]
        mlines = marked.split('\n')
        by_line = {}
        for idx, l in enumerate(lits):
            by_line.setdefault(line_of(src, l.start), []).append(idx)
        print(f'@ {rel(path)} sha={sha(src)} literals={len(lits)}')
        want = sorted(by_line)
        # 合并相邻的窗口
        windows = []
        for ln in want:
            a, b = max(1, ln - ctx), min(len(lines), ln + ctx)
            if windows and a <= windows[-1][1] + 1:
                windows[-1][1] = b
            else:
                windows.append([a, b])
        for a, b in windows:
            for no, text in enclosing(lines, a - 1):
                print(f'      in {no}: {text[:150]}')
            for ln in range(a, b + 1):
                text = mlines[ln - 1]
                if len(text) > args.width:
                    text = text[:args.width] + '…'
                flag = '>' if ln in by_line else ' '
                print(f'{flag}{ln:5}| {text}')
                for idx in by_line.get(ln, []):
                    l = lits[idx]
                    notes = []
                    try:
                        k = key_of(l, src)
                    except ValueError as e:
                        notes.append(f'!! {e}')
                        k = None
                    if k is not None:
                        if l.interps:
                            notes.append(f'key: {k}')
                        if k in table:
                            notes.append(f'= {table[k]}')
                    if call_before(src, l.start):
                        notes.append('(already wrapped)')
                    else:
                        why = suspect(src, l)
                        if why:
                            notes.append('?? ' + why)
                    if notes:
                        print(f'        {MARK_L}{idx}{MARK_R} ' + '   '.join(notes))
            print('      ···')
        print()


# ───────────────────────── apply

def parse_decisions(path):
    """决定文件：
        @ ios/Cuven/UI/X.swift sha=xxxxxxxxxx
        0 w English text          包进 L()，英文是后面这句（表里 / 前面已经有同一个键的可以不写）
        0 w@kind English text     包成 L("…", "kind")：同一句中文在这里要另一种英文（表里的键是「原文##kind」）
        0 w! English text         位置看着可疑（比较、日志……）但确实是界面文案，照样包
        1 s                       不动（逻辑用的、日志、不给人看的）
        2 k English text          不包（存成数据的中文值），但英文记进表里，显示的地方用 L10n.t(…)
        3 m                       不包，这一处之后手工改
        + 中文键 => English       额外的键（手工写的 L("…")、L10n.t(…) 用到的）
    英文（和 + 行的键）开头结尾有空格时写成 JSON 字符串："…"
    """
    files = {}
    extra = {}
    cur = None
    for no, raw in enumerate(read(path).split('\n'), 1):
        line = raw.rstrip('\r')
        if not line.strip() or line.lstrip().startswith('#'):
            continue
        if line.startswith('@'):
            m = re.match(r'@\s+(\S+)(?:\s+sha=(\w+))?', line)
            if not m:
                sys.exit(f'{path}:{no}: 看不懂的文件行')
            cur = files.setdefault(m.group(1), {'sha': m.group(2), 'items': {}})
            if m.group(2):
                cur['sha'] = m.group(2)
            continue
        if line.startswith('+'):
            m = re.match(r'\+\s*(.*?)\s*=>\s?(.*)$', line)
            if not m:
                sys.exit(f'{path}:{no}: 额外的键要写成「+ 中文 => English」')
            extra[unquote(m.group(1))[0]] = en_of(m.group(2))
            continue
        m = re.match(r'\s*(\d+)\s+(w!?(?:@\w+)?|[skm])(?:\s(.*))?$', line)
        if not m or cur is None:
            sys.exit(f'{path}:{no}: 看不懂这一行：{line[:80]}')
        cur['items'][int(m.group(1))] = (m.group(2), en_of(m.group(3) or ''))
    return files, extra


SUSPECT_BEFORE = re.compile(
    r'(?:==|!=|~=)\s*$'
    r'|\.(?:contains|hasPrefix|hasSuffix|starts|firstIndex|lastIndex|firstRange|ranges|trimmingPrefix)\(\s*(?:\w+:\s*)?$'
    r'|\.(?:range|replacingOccurrences|components|split|localizedCaseInsensitiveContains|localizedStandardContains|caseInsensitiveCompare)\(\s*(?:\w+:\s*)?$'
    r'|,\s*with:\s*$'
    r'|(?:CharacterSet\(charactersIn:|NSRegularExpression\(pattern:|Regex\(|NSPredicate\(format:)\s*$'
    r'|(?:\bprint|NSLog|fatalError|assertionFailure|preconditionFailure|\.log|\blog|Log\.note|\.debug|\.info|\.error|\.fault|\.notice|\.warning)\(\s*$'
    r'|(?:forKey|forHTTPHeaderField|suiteName|identifier|systemName|withExtension|forResource):\s*$'
    r'|(?<!accessibilityAction\()(?<!accessibilityAction\(\.default, )\bnamed:\s*$')


def suspect(src, lit):
    """这个位置包 L() 多半不对（比较、查找、日志、枚举原始值、case 模式）：返回原因，没问题返回 None"""
    a = src.rfind('\n', 0, lit.start) + 1
    b = src.find('\n', lit.end)
    before = src[a:lit.start]
    after = src[lit.end:b if b >= 0 else len(src)]
    if re.search(r'\bcase\s+\w+\s*=\s*$', before) or re.search(r'\bcase\b.*,\s*\w+\s*=\s*$', before):
        return '枚举的原始值不能是函数调用：用 k（显示的地方 L10n.t(…)）或 s'
    if re.match(r'\s*case\s', before) and ':' not in before:
        return 'case 的模式是拿来比较数据的：用 s'
    if SUSPECT_BEFORE.search(before):
        return '这里是比较 / 查找 / 日志 / 标识符：多半该用 s'
    if re.match(r'\s*(?:==|!=)', after):
        return '这里在和别的值比较：多半该用 s'
    if lit.depth == 0:
        for it in lit.interps:
            e = src[it.expr_start:it.expr_end]
            if re.search(r',\s*(?:specifier|format|style|privacy|align)\s*:', e) or re.match(r'\s*(?:Text|Image)\(', e):
                return '插值里用了 Text / Image / specifier 这种只有 SwiftUI 的 Text 认的写法：用 m 手工处理'
    return None


def cmd_apply(args):
    files, extra = parse_decisions(args.decisions)
    table = load_table()
    out = {}
    if args.out and os.path.exists(args.out):
        out = json.loads(read(args.out))
    errors = []
    edits = {}
    for path, spec in files.items():
        full = os.path.join(ROOT, path)
        src = read(full)
        if spec['sha'] and spec['sha'] != sha(src):
            errors.append(f'{path}: 文件和列出时不一样了（sha {sha(src)} ≠ {spec["sha"]}）：apply 只能在没改过的文件上跑一次')
            continue
        lits = cjk_literals(src)
        missing = [i for i in range(len(lits)) if i not in spec['items']]
        if missing:
            errors.append(f'{path}: 这些编号没有决定：{missing[:40]}{"…" if len(missing) > 40 else ""}')
        unknown = [i for i in spec['items'] if i >= len(lits)]
        if unknown:
            errors.append(f'{path}: 没有这些编号：{unknown}')
        wraps = []
        for i, (act, en) in sorted(spec['items'].items()):
            if i >= len(lits):
                continue
            l = lits[i]
            where = f'{path}:{line_of(src, l.start)} [{i}]'
            if act in 'sm':
                continue
            force = act.startswith('w!')
            ctx = act.split('@')[1] if '@' in act else None
            if act[0] == 'w' and not force:
                why = suspect(src, l)
                if why:
                    errors.append(f'{where}: {why}（确实是界面文案、确定要包就写 w!）')
                    continue
            try:
                k = key_of(l, src)
            except ValueError as e:
                errors.append(f'{where}: {e}（用 m 手工处理）')
                continue
            if ctx:
                k = k + '##' + ctx
            if not en:
                en = out.get(k) or table.get(k) or ''
            if not en:
                errors.append(f'{where}: 「{k}」没有英文')
                continue
            if k in out and out[k] != en:
                errors.append(f'{where}: 「{k}」前面译成「{out[k]}」，这里是「{en}」：同一个键只能一种译法（这里要另一种就写 w@语境）')
                continue
            if k in table and table[k] != en:
                errors.append(f'{where}: 「{k}」英文表里已经是「{table[k]}」，这里是「{en}」：照表里的来（英文不写就行）；这里确实要另一种就写 w@语境')
                continue
            n = k.split('##')[0].count('%@')
            seq, pos = placeholders(en)
            if seq > n or pos > n:
                errors.append(f'{where}: 「{k}」有 {n} 个插值，英文「{en}」用了更多')
                continue
            if n and seq + (1 if pos else 0) == 0:
                errors.append(f'{where}: 「{k}」有 {n} 个插值，英文「{en}」一个都没用')
                continue
            out[k] = en
            if act[0] == 'w':
                if call_before(src, l.start):
                    errors.append(f'{where}: 已经包过了')
                    continue
                wraps.append((l, ctx))
        edits[full] = (src, wraps)
    for k, en in extra.items():
        if k in out and out[k] != en:
            errors.append(f'额外的键「{k}」：前面是「{out[k]}」，这里是「{en}」')
        elif k in table and table[k] != en:
            errors.append(f'额外的键「{k}」：英文表里已经是「{table[k]}」，这里是「{en}」（要另一种就用「{k}##语境」当键）')
        n = k.split('##')[0].count('%@')
        seq, pos = placeholders(en)
        if seq > n or pos > n:
            errors.append(f'额外的键「{k}」有 {n} 个插值，英文「{en}」用了更多')
        if not en:
            errors.append(f'额外的键「{k}」没有英文')
        out[k] = en
    if errors:
        print('\n'.join(errors))
        sys.exit(f'\n{len(errors)} 处有问题，什么都没改。改好决定文件再跑。')
    total = 0
    for full, (src, wraps) in edits.items():
        # 从后往前插，前面的位置不变
        points = []
        for l, ctx in wraps:
            points.append((l.start, 'L('))
            points.append((l.end, f', "{ctx}")' if ctx else ')'))
        points.sort(key=lambda p: (p[0], p[1] == 'L('), reverse=True)
        for pos, text in points:
            src = src[:pos] + text + src[pos:]
        with open(full, 'w', encoding='utf-8') as f:
            f.write(src)
        total += len(wraps)
    if args.out:
        save_table(out, args.out)
    print(f'包了 {total} 处，{len(edits)} 个文件；英文 {len(out)} 条' + (f' → {args.out}' if args.out else ''))


# ───────────────────────── merge

def cmd_merge(args):
    table = load_table()
    conflicts = []
    added = 0
    for path in args.files:
        for k, v in json.loads(read(path)).items():
            v = norm_en(v)
            if k in table and table[k] != v:
                conflicts.append((k, table[k], v, os.path.basename(path)))
                if args.theirs:
                    table[k] = v
                continue
            if k not in table:
                added += 1
            table[k] = v
    save_table(table)
    print(f'加了 {added} 条，表里共 {len(table)} 条')
    if conflicts:
        print(f'\n{len(conflicts)} 个键有两种译法（{"用了后来的" if args.theirs else "留着表里原来的"}）：')
        for k, a, b, f in conflicts:
            print(f'  {json.dumps(k, ensure_ascii=False)}\n      表里：{a}\n      {f}：{b}')


# ───────────────────────── check

def used_keys(paths=None):
    """源码里 L("…") / L10n.t("…") 用到的键 → [(文件, 行)]；以及没包的中文字面量"""
    used = {}
    bare = []
    problems = []
    for path in swift_files(paths):
        src = read(path)
        for l in Lexer(src).run():
            kind = call_before(src, l.start)
            has = bool(CJK.search(l.own_text(src)))
            if kind is None:
                if has:
                    bare.append((rel(path), line_of(src, l.start), l.text(src)))
                continue
            if not has and kind == 't':
                continue
            try:
                k = key_of(l, src)
            except ValueError as e:
                problems.append(f'{rel(path)}:{line_of(src, l.start)}: {e}')
                continue
            if kind == 'L':
                c = context_after(src, l)
                if c:
                    k = k + '##' + c
            used.setdefault(k, []).append((rel(path), line_of(src, l.start)))
    return used, bare, problems


def cmd_check(args):
    table = load_table()
    mine = dict(table)
    if args.with_tables:
        mine = {}
        for t in args.with_tables:
            mine.update(json.loads(read(t)))
        table = {**table, **mine}
    used, bare, problems = used_keys(args.only or None)
    missing = []
    for k, where in sorted(used.items()):
        base = k.split('##')[0]
        if k not in table and base not in table:
            if not CJK.search(base):
                continue  # 没有中文的（纯符号、英文）不用翻
            missing.append((k, where[0]))
    for k, v in sorted(mine.items()):
        n = k.split('##')[0].count('%@')
        seq, pos = placeholders(v)
        if seq > n or pos > n:
            problems.append(f'英文表：「{k}」有 {n} 个插值，英文「{v}」用了更多')
        elif n and seq == 0 and pos == 0:
            problems.append(f'英文表：「{k}」有 {n} 个插值，英文「{v}」一个都没用')
        if not v.strip():
            problems.append(f'英文表：「{k}」的英文是空的')
        if CJK.search(v) and not args.allow_cjk:
            problems.append(f'英文表：「{k}」的英文里还有中文：{v}')
    baseline = set()
    if os.path.exists(BASELINE):
        baseline = {tuple(x) for x in json.loads(read(BASELINE))}
    fresh = [(p, n, t) for p, n, t in bare if (os.path.basename(p), t) not in baseline]
    if args.only and not args.bare:
        fresh = []
    ok = True
    if missing:
        ok = False
        print(f'这 {len(missing)} 句还没有英文（加到 ios/Shared/L10n/L10n.en.json）：')
        for k, (p, n) in missing:
            print(f'  {p}:{n}  {json.dumps(k, ensure_ascii=False)}')
    if problems:
        ok = False
        print('\n'.join(problems))
    if fresh:
        ok = ok and not args.strict
        print(f'\n这 {len(fresh)} 处中文字面量没包 L()（界面文案要包；逻辑用的、日志跑一下 baseline 记成基线）：')
        for p, n, t in fresh[:args.limit]:
            print(f'  {p}:{n}  {t[:100]}')
        if len(fresh) > args.limit:
            print(f'  …还有 {len(fresh) - args.limit} 处')
    unused = [k for k in mine if k not in used]
    print(f'\n源码里用到 {len(used)} 个键，英文表 {len(mine)} 条（其中 {len(unused)} 条源码里没有直接写：运行时查的 L10n.t）；没包的中文 {len(bare)} 处（基线 {len(baseline)}）')
    if args.unused:
        for k in sorted(unused):
            print(f'  只在表里：{json.dumps(k, ensure_ascii=False)}')
    sys.exit(0 if ok else 1)


def cmd_baseline(args):
    _, bare, _ = used_keys()
    items = sorted({(os.path.basename(p), t) for p, _, t in bare})
    with open(BASELINE, 'w', encoding='utf-8') as f:
        f.write('[\n')
        for i, (p, t) in enumerate(items):
            f.write('  ' + json.dumps([p, t], ensure_ascii=False) + (',\n' if i + 1 < len(items) else '\n'))
        f.write(']\n')
    print(f'基线：{len(items)} 处没包的中文字面量 → {rel(BASELINE)}')


# ───────────────────────── manual-diff

def strip_wraps(src):
    """把 L("…") 的那层去掉（留下字面量），用来和改之前比"""
    lits = Lexer(src).run()
    cuts = []
    for l in lits:
        if call_before(src, l.start) != 'L':
            continue
        j = l.start - 1
        while src[j] in ' \t\n':
            j -= 1
        # j 指着 "("，j-1 是 "L"
        k = l.end
        while k < len(src) and src[k] in ' \t\n':
            k += 1
        if k < len(src) and src[k] == ')':
            cuts.append((j - 1, l.start))
            cuts.append((l.end, k + 1))
        else:
            m = re.match(r'\s*,\s*"[^"\\]*"\s*\)', src[l.end:l.end + 80])
            if m:
                cuts.append((j - 1, l.start))
                cuts.append((l.end, l.end + m.end()))
    cuts.sort(reverse=True)
    for a, b in cuts:
        src = src[:a] + src[b:]
    return src


def cmd_manual_diff(args):
    base = args.base
    names = subprocess.run(['git', 'diff', '--name-only', base, '--', 'ios'], cwd=ROOT, capture_output=True, text=True).stdout.split()
    if args.files:
        want = {rel(f) for f in args.files}
        names = [n for n in names if n in want]
    total = 0
    for name in names:
        if not name.endswith('.swift'):
            continue
        old = subprocess.run(['git', 'show', f'{base}:{name}'], cwd=ROOT, capture_output=True, text=True)
        if old.returncode != 0:
            print(f'=== {name}（新文件）')
            continue
        new = strip_wraps(read(os.path.join(ROOT, name)))
        diff = list(difflib.unified_diff(old.stdout.split('\n'), new.split('\n'), lineterm='', n=args.context, fromfile='a/' + name, tofile='b/' + name))
        if diff:
            total += sum(1 for d in diff if d.startswith(('+', '-')) and not d.startswith(('+++', '---')))
            print('\n'.join(diff))
    print(f'\n人工改动 {total} 行', file=sys.stderr)


STALE_OWN = re.compile(r'^\s*(?:(?:private|fileprivate|public|internal|nonisolated|nonisolated\(unsafe\))\s+)*static\s+let\b|^(?:(?:private|fileprivate|public|internal)\s+)?(?:let|var)\s+\w+.*=')
STALE_STATE = re.compile(r'@(?:State|AppStorage|SceneStorage)\b')


def cmd_stale(args):
    """L("…") 写在只算一次的地方（static let、全局 let / var、@State 的初值）：换语言以后不会变，要改成用的时候再算"""
    n = 0
    for path in swift_files(args.files or None):
        src = read(path)
        lines = src.split('\n')
        for l in Lexer(src).run():
            if call_before(src, l.start) != 'L':
                continue
            ln = line_of(src, l.start)
            own = lines[ln - 1]
            why = None
            if STALE_OWN.match(own):
                why = 'static let / 全局'
            elif STALE_STATE.search(own):
                why = '@State 的初值'
            else:
                for no, text in enclosing(lines, ln - 1) + enclosing(lines, max(0, ln - 2)):
                    if re.match(r'(?:(?:private|fileprivate|public|internal|nonisolated)\s+)*static\s+let\b', text) or (re.match(r'(?:let|var)\s', text) and not lines[no - 1].startswith(' ')):
                        why = f'在 {no} 行的 static let / 全局里'
                        break
            if why:
                n += 1
                print(f'{rel(path)}:{ln}: [{why}] {own.strip()[:150]}')
    print(f'\n{n} 处', file=sys.stderr)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest='cmd', required=True)
    p = sub.add_parser('list')
    p.add_argument('files', nargs='+')
    p.add_argument('--context', type=int, default=3)
    p.add_argument('--width', type=int, default=220)
    p.set_defaults(fn=cmd_list)
    p = sub.add_parser('apply')
    p.add_argument('decisions')
    p.add_argument('--out', required=True)
    p.set_defaults(fn=cmd_apply)
    p = sub.add_parser('merge')
    p.add_argument('files', nargs='+')
    p.add_argument('--theirs', action='store_true')
    p.set_defaults(fn=cmd_merge)
    p = sub.add_parser('check')
    p.add_argument('--strict', action='store_true', help='有新出现的没包的中文也算失败')
    p.add_argument('--unused', action='store_true')
    p.add_argument('--allow-cjk', action='store_true')
    p.add_argument('--limit', type=int, default=60)
    p.add_argument('--only', nargs='+', metavar='FILE', help='只查这几个文件')
    p.add_argument('--with', dest='with_tables', nargs='+', metavar='JSON', help='连同这几份还没并进去的英文一起算（只查它们的格式）')
    p.add_argument('--bare', action='store_true', help='配 --only：也列出这些文件里没包的中文')
    p.set_defaults(fn=cmd_check)
    p = sub.add_parser('baseline')
    p.set_defaults(fn=cmd_baseline)
    p = sub.add_parser('stale')
    p.add_argument('files', nargs='*')
    p.set_defaults(fn=cmd_stale)
    p = sub.add_parser('manual-diff')
    p.add_argument('files', nargs='*')
    p.add_argument('--base', default='HEAD')
    p.add_argument('--context', type=int, default=2)
    p.set_defaults(fn=cmd_manual_diff)
    args = ap.parse_args()
    args.fn(args)


if __name__ == '__main__':
    main()
