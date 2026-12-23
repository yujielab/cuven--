// 图形字幕的样片：几句字的点阵（一个点一位），按蓝光 PGS 的写法写成 .sup。
// 点阵是文泉驿正黑渲染出来的；Linux 上没有认字的，只对图的大小；Mac 上拿系统的认字真认一遍
import zlib from 'node:zlib';

export const WORDS = [
  ["你好，世界", 232, 58, "eNrt1D1OwzAUAOBnvcELqhkYGKKEIzBmqJqrcASPGaLmVUVigxtwFle9BoMRFzATGQrm2Ul/cFJWFizZUfxFL8+/AP9lqkjQx5eb8yhpzq1JsfV+t0d3tPIUoZ5CLSEDUL9jAIfe0xhnv2EOlnu4FhNhMzHgYgLnHLALHzQTQyn32E1gLQlc660YRqO8D/19WCdB2IB2ChWj2Bo0YxQuBzTISONs0S1wRWdQugaJcE0JxmyVq7n7DBa64275kKIuOOxCu4ByhBVl0OibiJBiazIotcB7Rh6ePUX45NdLLbaPoFSKogtzrXH7DDOVhkXb9PgEs1mKylQB5fqJ8hFWpGzEByryFL+g+Iq4NtXLKXoH6tNk/NAK11buEqzeTVZFXFmxS8IWG5OhBZ0jOVgmmAueIP7nPGCbJnTEGtp+4sPeLeMnA9YBP8w08pKV4i1F7NEi3eKrTZEi3oVtsnEJyh5DnpL6hC64VrxvOz62BywIEsyPyMsTz+714fAvB/RhDXgafuBuwGU8fhFvD6gHbEIT75QTvIOrczfcH5ZvL3b2jw=="],
  ["图形字幕也能看了", 376, 59, "eNrt1j1u2zAUAODHclCGgMyYwTB7DAE1pBzFR/DowYgZeMhS1Bco0KNUQA6QKzBTtkJFhgooK/X9UA6lpkWBDl0iIIYtfaben+gAvB7//1jTS6k9vqqALxfjhYsXeTvjl+m86tIbPeARRh5nfAUlgEXxK9f4t5vxHfEiW1D7M4CAC3SF55vz9/vEt8ivABb4VpbVfpm49Xs6NeGtL1VDMU05lAYcMH8ORoN6aMoiTHmVeAUbPFskvlDBgb4LpcXVSwncNchXie/mfAB9E8raU3hc4ZpS3Q8N827GHwf80JY9nPgu47pNHK9G4sM3MLCtqeKbU6+0j9YTL5op18MtFnBXh7HZoINwjt36kXOdFzYWUA+x9idOSeubfskc81AYpB/5PhDvqYYgPXX4TX24r5hXasLdgBzflVhFJbyigG5vI/NLbo6DFLv7yvwMeU0damSg9PHQSd0xV15B+HDDHDJOqelPWEHm1qfSUjBFVCPfAN838ffEcYHo6FSXuGNuh454kXFfdMIpE9WmYNzHxB021ELGXTXOTOoE8fMFcQOlxTFc5rxy48yApMv3HjkXXJ4m4T9sR5zikHQ5xZGTrzN+eDowpzgkSjvn19JX5sdH3/LMUBxGJgGDX5wqA9Bn/POh4VS5ji/xRn/J+AecCOLX8jhilCuawFMwOhT3eaqKu2ojrBPfhm3GbWOPOQcZgg2tabhVoSL+MDB33pksGP92zfxKJa4D7gG0es98D9cTXtKHreGOErc8f8gj8XcR4oTzPrORATbSFAwVeUuVqVvoJnzvhVNHiQ8+WC4kMPewtnmqrhXupO7Fdx+wqsQtBlNJeGEywBAMP4rI9RPyFW+6Ng3BJBjsMfNd4nfIz5kb5uWM47yrYPj3BC+80cjhD9xA0I2hjVnq7h/633NuPD4RrnnmUfiS+WaSKnMs4h5OPOBFeuCqCXetBIO3clD09KGHcY+j3kajuxVyCcaFE6+AfwpVnHHV0k4gnJ8f4eewD1NOQXZGNbQTJJ7/XnPoKvztfwOb13+I/u34CXmeB+w="],
  ["上面写着时间和地点", 416, 59, "eNrt1j1u2zAUAGCyLMAOgbR08KDa6Q3azYMQ5UgaNQQ2jVwjB+nITr1ECtDN4JXdNBhi33ukqD/LQrJ0CQ1YNMUPfvwnY+/pP6ZvbzBVeCaxZDWuIvTErFpjfI0avj77X8nIOEyK5fDxhlt8cocmG5s91rbBrNlD+z9kCmcWzYbVTEI9eF3BC715ZpcMFVGZUCyFkILJ0cC7vbtk8mgK+LNGHsjcQWteaZJNMKVkGdf4PnXYOm9wUExFsbGSsWBurpqyZ2w0bGL6sdmeMXNmNTDcjM3JufPY1H2T4siEmYZ5G4xwTc+clgzFRmbvmlJK91e7gUmE2kqaDrUvaI1KeqbZzhs1NDB2FNsvO28gMzQP3jizxRpnNDClgilp5mO6ZJol44yKZkdGWjCln80jw2D9QGzuRUfjyBS6Z6g9ro4mp/YcTWfUFWMnhsbUaTTfJ4Zis3HfgT6wrYEOC3Nn3kAXmNZgbPy3vWJw1lDHoalaI57PSwZ3s6F52l0xtPZkMHlr5FO+ZNIfI5NmKzRfdW8ejExR+PasW7P26+c4MTQ+ZHbBrIbmyxHX3HRM0fB662OLczQnsznok522B7qtLqXtGxzTiswd1y9/ZowwZFxnLO2jNZhHWI3sw9RwRe1xMbafBo000Ne4gmlJjvuNhT6I7bnH2FJN5v72Jr1keu3p9jeJGaFsmUk1Y/yZ1TMfMSOVKddS4ymAm9+SYcFUaxFM2BNnDfMZyU2VcnPBFHRcTI2BE1Bv04PprgIU28Z2Zj00OBRC51LZkUlNjI2fqXivBiYTemJ0Z2pvWGsK1wgFXVCN7iBpl4XTOwm7UExSZZxVr7sKCfbpbXeo2/erJ2P/ALZbPRY="],
  ["Nobody is going to believe this", 624, 61, "eNrtlr1uGzkQx4dhwRSBeA8gLF9DBU/7Sir3kAWWhgs/xr1IChouUt4b5Nhdy+CAM4uFeP8hdyWtoyg+xxekECHYHA75W3I4HyS6tmu7tmv7WZqMZPFPT6Jy/Lc7mdA9me/rqF6MRiqU16alV6WNz6U1X6U1l2ln25JGT2lV++lH0UQ8dM0zaX98nSaPtPY/0N4W2psT2i8FHWmGD4XmLtLeQvvRWcpOm0Atfh/vSGGuyFhoHkkn6hrjRd6RyBES5ifSI9+pSQ2tKHvWfM7YE7rywVmZg24j5UTDX3duBZrKAafb869rhogJvAYSzjKWUU3DqGk1af7OTImgeavw2SGJPFJ+rDQNDQ17GjJoOam6BhLJP+uoprzXtMZS1jxmpiSS98Fql3ToZdiK2N76QmNLJENJu874pG8iWwcSYgejynVaRA0a9Kz5R4GGbqFhud9K34hgbv0atIbNHMHEFOMqvGEJ96xdlB60oO7cWrNHNDRKpljcUbQNYXuNclp6fTPRYPagbgLWGbIFjm/hQuU0irmgbZpKS4Jpm6c0TK00ukQThSZvmbY+0th/Omup0QQr4GOYugHNVNqtFwHkiSYhYT7uDaNaOXQ2lt1workvaa7S3CVazkzL+cHv2rwvFmWaZ5pd0mLHdzo+h3YfTmmKvdGvn9B2xXs93+lM05S+TWNHhl8sabtdiazINHmgxYXdePfwFhGCneIUNI4l6VdLWhc4pg0207czTT2cpVFc0GAeuNg5Gh+t3c80PsQ52ucFjXpo1YcFbVNpPWjpSHPnaX5B2xZasczkve5XX2hQ5sD+Wuy2p4P3soMLYu99Q7/5hjPhTGv4W+NpZFWaBQ0bmWkl7X4ZC+69n2KBac1EM9QzzRummVNaVKc0SIVWoh4d996ZGqdHmhhLDrE1hzgOAxB6ppUcMtPMnEMOGYlaVzKSqbFQ7Eajuo+rmETsRRoqDRmPBDuJYbLlMZQOSCQ/bPkkSFJIdK1TPrGmxILvKy2HFefehNzrtJtzb86cfsstsKjTwLHzO/J7yb2QDMmqKbTivdSL7N+hxAwRdcFxYumKg7U5mJGqh4CjEiSSKDWmVJkWHWRxzxqmcfwwDfXtHbYE+xt4XKlvqADYW0QNrHvjipAgkZSBKyNoOnA2GsrLqHjIcOadcHiuiHCo9Q3X+he11cnbaq7B9tL75AfS1q9Ks69JU+lACzT3t6S/lybS4cVlXPuyg6rjmy2zC1evYe99SRPHIw3Zz5/Ag+d7mz5u6LDLa/tf2r9MiYqX"],
].map(([text, width, height, bits]) => {
  bits = zlib.inflateSync(Buffer.from(bits, 'base64'));
  // 字真正占的那一块多宽多高
  const xs = [], ys = [];
  for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) if (bits[y * (width >> 3) + (x >> 3)] >> (7 - (x & 7)) & 1) { xs.push(x); ys.push(y); }
  const wide = l => l.reduce((a, b) => Math.max(a, b)) - l.reduce((a, b) => Math.min(a, b)) + 1;
  return { text, width, height, bits, box: [wide(xs), wide(ys)] };
});

/** 一行一行压：一样的连着写 */
function rle({ width, height, bits }) {
  const out = [], row = (width + 7) >> 3;
  for (let y = 0; y < height; y++) {
    for (let x = 0, n; x < width; x += n) {
      const on = i => bits[y * row + (i >> 3)] >> (7 - (i & 7)) & 1, c = on(x);
      for (n = 1; x + n < width && on(x + n) === c && n < 16383;) n++;
      if (c) for (let k = n; k > 0;) { const m = Math.min(k, 63); m < 3 ? out.push(...Array(m).fill(1)) : out.push(0, 0x80 | m, 1); k -= m; }
      else n < 64 ? out.push(0, n) : out.push(0, 0x40 | n >> 8, n & 255);
    }
    out.push(0, 0);
  }
  return Buffer.from(out);
}
const u16 = n => [n >> 8 & 255, n & 255];

/** 一屏一屏：[从几秒, 到几秒, [[第几句, 从上往下多少], …]]。画面 1280×720 */
export function sup(screens) {
  const out = [];
  let number = 0;
  const part = (t, type, data) => {
    const h = Buffer.alloc(13), pts = Math.round(t * 90000);
    h.write('PG'); h.writeUInt32BE(pts, 2); h.writeUInt32BE(pts, 6); h[10] = type; h.writeUInt16BE(data.length, 11);
    out.push(h, Buffer.from(data));
  };
  const show = (t, state, list) => {
    const at = list.map(([i, y]) => ({ w: WORDS[i], x: (1280 - WORDS[i].width) >> 1, y }));
    part(t, 0x16, [...u16(1280), ...u16(720), 0x10, ...u16(number++), state, 0, 0, at.length, ...at.flatMap((o, k) => [...u16(k), k, 0, ...u16(o.x), ...u16(o.y)])]);
    part(t, 0x17, at.length ? [at.length, ...at.flatMap((o, k) => [k, ...u16(o.x), ...u16(o.y), ...u16(o.w.width), ...u16(o.w.height)])] : [1, 0, 0, 0, 0, 0, 0, 1, 0, 1]);
    if (at.length) part(t, 0x14, [0, 0, 1, 235, 128, 128, 255]);
    at.forEach((o, k) => { const d = rle(o.w), n = d.length + 4; part(t, 0x15, [...u16(k), 0, 0xC0, n >> 16, ...u16(n), ...u16(o.w.width), ...u16(o.w.height), ...d]); });
    part(t, 0x80, []);
  };
  for (const [from, to, list] of screens) { show(from, 0x80, list); show(to, 0, []); }
  return Buffer.concat(out);
}
