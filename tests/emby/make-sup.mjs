// 拼一条最小的 PGS 图形字幕（.sup）：1 秒时出一个小白块，4 秒时消失。看服务器转码时会不会自作主张把它烧进画面
// 用法：node make-sup.mjs <输出>
import fs from 'node:fs';

const u16 = v => [v >> 8 & 255, v & 255], u32 = v => [...u16(v >>> 16), ...u16(v & 65535)];
const seg = (ms, type, body) => [0x50, 0x47, ...u32(ms * 90), ...u32(0), type, ...u16(body.length), ...body];
const row = [1, 1, 2, 0x00, 0x03, 1, 1, 0x00, 0x00], rle = [...row, ...row, ...row];
const pcs = (n, on) => [...u16(1280), ...u16(720), 0x10, ...u16(n), 0x80, 0, 0, on ? 1 : 0, ...(on ? [0, 0, 0, 0, ...u16(100), ...u16(600)] : [])];
const wds = [1, 0, ...u16(100), ...u16(600), ...u16(8), ...u16(3)];
const pds = [0, 0, 1, 235, 128, 128, 255, 2, 16, 128, 128, 255];
const ods = [0, 0, 0, 0xC0, 0, 0, rle.length + 4, ...u16(8), ...u16(3), ...rle];
fs.writeFileSync(process.argv[2], Buffer.from([
  ...seg(1000, 0x16, pcs(1, true)), ...seg(1000, 0x17, wds), ...seg(1000, 0x14, pds), ...seg(1000, 0x15, ods), ...seg(1000, 0x80, []),
  ...seg(4000, 0x16, pcs(2, false)), ...seg(4000, 0x17, wds), ...seg(4000, 0x80, []),
]));
