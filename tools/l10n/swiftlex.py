#!/usr/bin/env python3
"""A small Swift lexer that finds string literals (with nested interpolation), skipping comments.

Used to list / rewrite string literals that contain CJK text.
"""
import re
import sys
from dataclasses import dataclass, field

CJK = re.compile(r'[\u2e80-\u2eff\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uff00-\uffef]')
# Han only (no punctuation): used to decide "is this really Chinese text"
HAN = re.compile(r'[\u3400-\u4dbf\u4e00-\u9fff]')


@dataclass
class Interp:
    start: int  # offset of the backslash
    expr_start: int  # offset just after "("
    expr_end: int  # offset of the closing ")"
    end: int  # offset just after ")"


@dataclass
class StrLit:
    start: int  # offset of the first delimiter char (# or ")
    end: int  # offset just after the last delimiter char
    hashes: int
    multiline: bool
    depth: int  # nesting depth (0 = not inside another literal's interpolation)
    parent: "StrLit|None" = None
    interps: list = field(default_factory=list)
    children: list = field(default_factory=list)
    segments: list = field(default_factory=list)  # (start, end) of literal text pieces

    def text(self, src):
        return src[self.start:self.end]

    def own_text(self, src):
        return ''.join(src[a:b] for a, b in self.segments)


class Lexer:
    def __init__(self, src):
        self.s = src
        self.n = len(src)
        self.lits = []  # all literals, in order of start
        self.comments = []  # (start, end)

    def run(self):
        self._code(0, None, 0, stop_at_paren=False)
        self.lits.sort(key=lambda l: l.start)
        return self.lits

    # scan code from i; if stop_at_paren, return the offset of the matching ")" for an interpolation
    def _code(self, i, parent, depth, stop_at_paren):
        s, n = self.s, self.n
        paren = 0
        while i < n:
            c = s[i]
            if c == '/' and i + 1 < n and s[i + 1] == '/':
                j = s.find('\n', i)
                if j < 0:
                    j = n
                self.comments.append((i, j))
                i = j
                continue
            if c == '/' and i + 1 < n and s[i + 1] == '*':
                j = i + 2
                lvl = 1
                while j < n and lvl > 0:
                    if s.startswith('/*', j):
                        lvl += 1
                        j += 2
                    elif s.startswith('*/', j):
                        lvl -= 1
                        j += 2
                    else:
                        j += 1
                self.comments.append((i, j))
                i = j
                continue
            if c == '#':
                # raw string?  #"..."#  or #"""..."""#
                j = i
                while j < n and s[j] == '#':
                    j += 1
                if j < n and s[j] == '"':
                    i = self._string(i, j - i, parent, depth)
                    continue
                if j < n and s[j] == '/':
                    # extended regex literal #/.../#
                    hashes = j - i
                    close = '/' + '#' * hashes
                    k = s.find(close, j + 1)
                    if k < 0:
                        k = n
                    i = k + len(close)
                    continue
                i = j
                continue
            if c == '"':
                i = self._string(i, 0, parent, depth)
                continue
            if stop_at_paren:
                if c == '(':
                    paren += 1
                elif c == ')':
                    if paren == 0:
                        return i
                    paren -= 1
            i += 1
        return i

    def _string(self, i, hashes, parent, depth):
        s, n = self.s, self.n
        start = i
        i += hashes
        multiline = s.startswith('"""', i)
        q = '"""' if multiline else '"'
        i += len(q)
        lit = StrLit(start=start, end=-1, hashes=hashes, multiline=multiline, depth=depth, parent=parent)
        if parent is not None:
            parent.children.append(lit)
        self.lits.append(lit)
        close = q + '#' * hashes
        esc = '\\' + '#' * hashes
        seg = i
        while i < n:
            if s.startswith(close, i):
                lit.segments.append((seg, i))
                i += len(close)
                lit.end = i
                return i
            if s.startswith(esc, i):
                j = i + len(esc)
                if j < n and s[j] == '(':
                    lit.segments.append((seg, i))
                    k = self._code(j + 1, lit, depth + 1, stop_at_paren=True)
                    lit.interps.append(Interp(start=i, expr_start=j + 1, expr_end=k, end=k + 1))
                    i = k + 1
                    seg = i
                    continue
                # other escape: skip the next char
                i = j + 1
                continue
            if not multiline and s[i] == '\n':
                # unterminated: bail out
                lit.segments.append((seg, i))
                lit.end = i
                return i
            i += 1
        lit.segments.append((seg, i))
        lit.end = i
        return i


def line_of(src, off):
    return src.count('\n', 0, off) + 1


def line_text(src, off):
    a = src.rfind('\n', 0, off) + 1
    b = src.find('\n', off)
    if b < 0:
        b = len(src)
    return src[a:b]


def has_cjk(lit, src):
    return bool(CJK.search(lit.own_text(src)))


def has_han(lit, src):
    return bool(HAN.search(lit.own_text(src)))


if __name__ == '__main__':
    import os
    total = 0
    for root in sys.argv[1:]:
        paths = []
        if os.path.isfile(root):
            paths = [root]
        else:
            for dp, dn, fn in os.walk(root):
                for f in sorted(fn):
                    if f.endswith('.swift'):
                        paths.append(os.path.join(dp, f))
        for p in sorted(paths):
            src = open(p, encoding='utf-8').read()
            lits = Lexer(src).run()
            for l in lits:
                if has_cjk(l, src):
                    total += 1
                    print(f"{p}:{line_of(src, l.start)}:d{l.depth}: {l.text(src)[:160]!r}")
    print("total", total, file=sys.stderr)
