#!/usr/bin/env python3
# 生成 ios/Cuven/Core/Obfuscation.swift：把后端主机名等常量以异或字节存进二进制，运行时还原。
#
# 为什么要这样：发出去的是未签名 IPA，各人用自己的 Apple ID 重签，二进制里的 __TEXT 没有加密
# （App Store 的 FairPlay 只在商店分发时才加），谁拿到包都能 `strings Cuven` 把后端拓扑一次抄走。
# 这里把这些主机名异或存着，`strings` 看不到，抬高「照着二进制扒」的门槛。
# 真正的机密（口令、胡椒、令牌）本来就只在后端 / 钥匙串，这里不碰——客户端混淆只防静态分析，
# 决心够大、拿着二进制的人仍能还原（key 也在包里），所以不拿它当保密手段。
#
# 改主机名就改下面的 ENTRIES 再跑：`python3 tools/harden/genobf.py`（会就地覆盖那个 .swift，并自检往返）。

import os
import sys

# 32 字节的 key，拆成两段，运行时异或起来才成形（二进制里不留一段明摆着的 key 数组）。
# 固定值：换了这里，所有密文都得重算（本脚本会重算，手改的别的地方不会）。
KA = [0x5B, 0xE2, 0x11, 0xA7, 0x3C, 0xD0, 0x6F, 0x94, 0x28, 0xB5, 0x4E, 0xF1, 0x07, 0x9A, 0x63, 0xCC,
      0x81, 0x2D, 0xF6, 0x50, 0xAB, 0x19, 0xC4, 0x72, 0x3E, 0x8F, 0xD7, 0x60, 0x15, 0xBE, 0x49, 0xA2]
KB = [0x17, 0x4C, 0x9E, 0x30, 0xF8, 0x6B, 0x25, 0xC1, 0x8A, 0x53, 0x0D, 0xB4, 0x7F, 0x26, 0xE9, 0x58,
      0x3B, 0xC6, 0x91, 0x04, 0xDE, 0x67, 0x1A, 0xA5, 0x72, 0x39, 0x80, 0xFD, 0x4B, 0x12, 0xE7, 0x5C]
KEY = [a ^ b for a, b in zip(KA, KB)]
N = len(KEY)

# 要混淆的常量：Swift 里的名字 -> 明文。注释里会写上明文，方便维护（源码本来就是公开仓库，
# 混淆保护的是二进制，不是源码）。
ENTRIES = [
    ("streamBase",    "https://stream.cuven.online"),      # 直连 Stream Worker（主 API）
    ("streamHost",    "stream.cuven.online"),
    ("securityHost",  "security.cuven.us"),                 # 账户后端
    ("securityBase",  "https://security.cuven.us"),
    ("watchBase",     "https://watch.cuven.us"),            # 一起看
    ("captionsBase",  "https://captions.cuven.us"),         # 字幕翻译（没有中文字幕的综艺）
    ("requestsHost",  "tj.cuven.us"),                       # 请求添加
    ("requestsBase",  "https://tj.cuven.us"),
    ("feedbackReport","https://feedback.cuven.us/report"),  # 晃动报告
    ("probeBase",     "https://probe.cuven.us"),            # 边缘测速
    ("passNode",      "pass.cuven.us"),                     # Cuven Pass Pro 自带节点
]


def salt_for(name: str) -> int:
    # 按名字定一个稳定的 salt（1..250），每条用不一样的 key 偏移，密文里相同的子串不会对齐。
    return sum(name.encode("utf-8")) % 250 + 1


def encode(plain: str, salt: int) -> list:
    pt = plain.encode("utf-8")
    return [pt[i] ^ KEY[(i + salt) % N] for i in range(len(pt))]


def decode(cipher: list, salt: int) -> str:
    # 和 Swift 的 Obf.r 一模一样；用来自检往返
    out = bytes(cipher[i] ^ KEY[(i + salt) % N] for i in range(len(cipher)))
    return out.decode("utf-8")


def fmt_bytes(b: list) -> str:
    return ", ".join("0x%02X" % x for x in b)


def main() -> int:
    # 自检：每条 decode(encode(x)) == x
    for name, plain in ENTRIES:
        s = salt_for(name)
        if decode(encode(plain, s), s) != plain:
            print("往返自检失败：", name, file=sys.stderr)
            return 1

    lines = []
    lines.append("import Foundation")
    lines.append("")
    lines.append("// 字符串混淆：后端主机名等常量以异或字节存进二进制，运行时还原，挡住对 IPA 的静态分析")
    lines.append("// （`strings` / 直接 grep 二进制拿后端拓扑）。真正的机密始终只在后端 / 钥匙串。")
    lines.append("// 本文件由 tools/harden/genobf.py 生成，别手改；改主机名就改那个脚本再跑一遍。")
    lines.append("// 说明见 README「加固」。")
    lines.append("")
    lines.append("enum Obf {")
    lines.append("    // 两段异或起来才是真正的 key（二进制里不留一段明摆着的 key 数组）")
    lines.append("    private static let ka: [UInt8] = [%s]" % fmt_bytes(KA))
    lines.append("    private static let kb: [UInt8] = [%s]" % fmt_bytes(KB))
    lines.append("    private static let k: [UInt8] = {")
    lines.append("        var r = [UInt8](repeating: 0, count: ka.count)")
    lines.append("        for i in 0..<ka.count { r[i] = ka[i] ^ kb[i] }")
    lines.append("        return r")
    lines.append("    }()")
    lines.append("")
    lines.append("    /// 还原一条：密文字节按 (下标 + salt) 取 key 异或回去")
    lines.append("    static func r(_ c: [UInt8], _ salt: Int) -> String {")
    lines.append("        let n = k.count")
    lines.append("        var out = [UInt8](repeating: 0, count: c.count)")
    lines.append("        for i in 0..<c.count { out[i] = c[i] ^ k[(i &+ salt) % n] }")
    lines.append("        return String(decoding: out, as: UTF8.self)")
    lines.append("    }")
    lines.append("}")
    lines.append("")
    lines.append("/// 后端主机名 / 地址（混淆存着，第一次用时还原）。真正的机密不在这里。")
    lines.append("enum Backend {")
    width = max(len(name) for name, _ in ENTRIES)
    for name, plain in ENTRIES:
        s = salt_for(name)
        c = encode(plain, s)
        pad = " " * (width - len(name))
        lines.append("    static let %s%s = Obf.r([%s], %d)  // %s" % (name, pad, fmt_bytes(c), s, plain))
    lines.append("}")
    lines.append("")

    out = "\n".join(lines)

    here = os.path.dirname(os.path.abspath(__file__))
    dest = os.path.normpath(os.path.join(here, "..", "..", "ios", "Cuven", "Core", "Obfuscation.swift"))
    if "--stdout" in sys.argv:
        sys.stdout.write(out)
    else:
        with open(dest, "w", encoding="utf-8") as f:
            f.write(out)
        print("已写出", dest)
        print("自检通过：%d 条常量往返一致" % len(ENTRIES))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
