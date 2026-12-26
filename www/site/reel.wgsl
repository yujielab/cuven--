// 技术那章的实时 3D：一只眼睛 → 几十万个光点飞成一幅画面、再展开成立体 → 一扇能往里看的窗。
// 只在这里写一份 WGSL；没有 WebGPU 的浏览器用 www/tools/glsl.mjs 翻出来的 GLSL（reel.gl.json），改了这里要重新翻。
// 单位：窗的半高是 1；屏幕坐标 q 竖着是 ±1。颜色按 sRGB 的编码值算，超过 1 的部分在 HDR 屏上比白色还亮。

struct U {
  a: vec4f, // 画布宽、高、时间、HDR 余量（0 是普通屏）
  b: vec4f, // 眼睛（看的人）的位置 xyz、屏幕半高等于几个窗半高
  c: vec4f, // 绕着看：左右角、上下角；窗的宽高比；取景往哪边偏
  d: vec4f, // 清楚的那幅有多实、远景虚多少、人虚多少、光点有多实
  e: vec4f, // 注视点（窗坐标）xy、注视圈有多实、扫描光走到哪一层
  f: vec4f, // 画着的那只眼：中心 xy、虹膜半径、瞳孔占多少
  g: vec4f, // 它看的方向 xy、有多实、绕着转的那一圈有多实
  h: vec4f, // 聚成画面的进度、展开的深度、横几个点、竖几个点
  i: vec4f, // 对焦的距离、景深、字幕有多实、窗有多实
  j: vec4f, // 画面放大多少、眼到窗的标准距离、绕着哪一层转、光点大小
  k: vec4f, // 场景的中心挪到屏幕哪儿 xy
  l: vec4f, // 虹膜上每个光点多亮（点越密越暗，叠起来一样亮）
}
@group(0) @binding(0) var<uniform> u: U;
@group(0) @binding(1) var sc: sampler;      // 边上夹住
@group(0) @binding(2) var sr: sampler;      // 一直重复
@group(0) @binding(3) var tf: texture_2d<f32>; // 远景
@group(0) @binding(4) var tw: texture_2d<f32>; // 人（乘过透明度）
@group(0) @binding(5) var tn: texture_2d<f32>; // 噪声：r 256 格，g 64 格，b 32 格，a 8 格
@group(0) @binding(6) var tu: texture_2d<f32>; // 字幕和按钮
@group(0) @binding(7) var td: texture_2d<f32>; // 深度：r 看到的，g 人后面的

const PI = 3.14159265;
const PA = 1.7777778;          // 画面的宽高比
const WL = .795;               // 水面在画面里的高度
const MOON = vec2f(.665, .345);
const LAMP = vec2f(.3375, .6233);
const ORB = 2.15;              // 眼球半径是虹膜的几倍

fn n1(p: vec2f) -> f32 {
  let i = floor(p);
  let f = fract(p);
  let g = f * f * (3. - 2. * f);
  return textureSampleLevel(tn, sr, (i + g + .5) / 256., 0.).r;
}
fn ign(p: vec2f) -> f32 { return fract(52.9829189 * fract(dot(p, vec2f(.06711056, .00583715)))); }
fn rr(p: vec2f, h: vec2f, r: f32) -> f32 {
  let q = abs(p) - h + r;
  return length(max(q, vec2f(0.))) + min(max(q.x, q.y), 0.) - r;
}
fn h4(n: u32) -> vec4f {
  var v = vec4u(n, n * 747796405u + 1u, n ^ (n >> 7u) ^ 2654435769u, (n + 13u) * 2891336453u) * 1664525u + 1013904223u;
  v.x += v.y * v.w; v.y += v.z * v.x; v.z += v.x * v.y; v.w += v.y * v.z;
  v = v ^ (v >> vec4u(16u));
  v.x += v.y * v.w; v.y += v.z * v.x; v.z += v.x * v.y; v.w += v.y * v.z;
  return vec4f(v >> vec4u(8u)) / 16777216.;
}

// ── 虚化：越亮的地方散得越开，像镜头里的光斑
fn tapF(uv: vec2f, b: f32, lod: f32, j: f32) -> vec3f {
  if (b < .01) { return textureSampleLevel(tf, sc, uv, lod).rgb; }
  let r = b * .017;
  let l = max(lod, log2(r * 440.));
  var c = vec3f(0.);
  var w = 0.;
  for (var i = 0; i < 12; i++) {
    let f = sqrt((f32(i) + .5) / 12.);
    let a = f32(i) * 2.399963 + j * 6.2831853;
    let s = textureSampleLevel(tf, sc, uv + vec2f(cos(a) / PA, sin(a)) * f * r, l).rgb;
    let k = 1. + 3. * dot(s, s);
    c += s * k; w += k;
  }
  return c / w;
}
fn tapW(uv: vec2f, b: f32, lod: f32, j: f32) -> vec4f {
  if (b < .01) { return textureSampleLevel(tw, sc, uv, lod); }
  let r = b * .017;
  let l = max(lod, log2(r * 440.));
  var c = vec4f(0.);
  for (var i = 0; i < 10; i++) {
    let f = sqrt((f32(i) + .5) / 10.);
    let a = f32(i) * 2.399963 + j * 6.2831853;
    c += textureSampleLevel(tw, sc, uv + vec2f(cos(a) / PA, sin(a)) * f * r, l);
  }
  return c / 10.;
}

// ── 正在放的那部片子：水会动、云在飘、偶尔有颗流星
fn farAt(v: vec2f, b: f32, lod: f32, j: f32) -> vec3f {
  let T = u.a.z;
  let hot = u.a.w;
  let dy = v.y - WL;
  if (dy > 0.) {
    let k = dy / (1. - WL);
    let r1 = n1(vec2f(v.x * 30., dy * 300. / (1. + k * 3.) - T * 1.3)) - .5;
    let r2 = n1(vec2f(v.x * 85. + T * .5, dy * 800. / (1. + k * 4.) + T * 2.1)) - .5;
    let m = vec2f(v.x + (r1 * .010 + r2 * .004) * (.25 + k * 2.2), WL - dy * 1.35 + r1 * .016 * (.2 + k));
    var c = tapF(m, b, lod, j) * (.64 - .30 * k) + vec3f(.004, .012, .024);
    let gx = (v.x - MOON.x) / (.013 + .05 * k);
    let g = exp(-gx * gx);
    let s = smoothstep(.55, .80, n1(vec2f(v.x * 95., dy * 1150. / (1. + k * 4.2) - T * 3.))) + .5 * smoothstep(.60, .85, n1(vec2f(v.x * 210. + T, dy * 2300. / (1. + k * 4.) + T * 2.)));
    c += g * s * (1.10 - .5 * k) * vec3f(1., .95, .82) * mix(1. + hot * .8, .35, b);
    return c;
  }
  var c = tapF(v, b, lod, j);
  let md = length((v - MOON) * vec2f(PA, 1.));
  // 比白还亮的只给月亮里亮的地方：暗斑留在白以下，屏幕没有余量的时候（亮度拉满、太阳底下）也不会糊成一块白饼
  c *= 1. + hot * .75 * smoothstep(.134, .126, md) * smoothstep(.82, .96, dot(c, vec3f(.33)));
  // 星星一闪一闪
  let dot0 = max(dot(c - textureSampleLevel(tf, sc, v, 4.).rgb, vec3f(.33)) - .06, 0.) * smoothstep(.16, .20, md) * smoothstep(.45, .38, v.y);
  c += dot0 * (n1(v * vec2f(700., 400.) + T * 1.4) - .3) * 3.;
  if (v.y < .62) {
    let n = n1(v * vec2f(5., 17.) + vec2f(T * .05, 0.)) * .6 + n1(v * vec2f(13., 41.) + vec2f(T * .09, 9.)) * .4;
    let cl = smoothstep(.50, .84, n) * smoothstep(.62, .36, v.y) * smoothstep(.02, .2, v.y);
    c = mix(c, c * .5 + vec3f(.56, .69, .87) * exp(-md * 3.1) * .66, cl * .55);
    // 流星，十秒一颗
    let t = T * .1 + .35;
    let id = floor(t);
    let s = fract(t) * 10.;
    if (s < .9) {
      let o = vec2f(.12 + .30 * fract(id * .618), .06 + .14 * fract(id * .37));
      let dir = normalize(vec2f(.86, .34));
      let w = (v - o) * vec2f(PA, 1.);
      let along = dot(w, dir) - s * .95;
      let off = abs(dot(w, vec2f(-dir.y, dir.x)));
      c += vec3f(.85, .93, 1.) * exp(-off * 900.) * smoothstep(-.30, 0., along) * step(along, 0.) * sin(s / .9 * PI) * (1. + hot);
    }
  }
  return c;
}
fn whoAt(v: vec2f, b: f32, lod: f32, j: f32) -> vec4f {
  let T = u.a.z;
  var m = v;
  let s = smoothstep(.276, .200, v.x) * smoothstep(.488, .518, v.y) * smoothstep(.606, .575, v.y);
  m.y += s * (.0125 * sin(v.x * 62. + T * 4.6) + .006 * sin(v.x * 37. + T * 2.9));
  let g = smoothstep(.77, .80, v.y) * smoothstep(.24, .40, abs(v.x - .30) + .2);
  m.x += g * .0011 * sin(T * 1.6 + v.x * 48.) * (1. + .6 * sin(T * .7));
  let c = tapW(m, b, lod, j);
  let d = length((v - LAMP) * vec2f(PA, 1.));
  let fl = .84 + .16 * n1(vec2f(T * 6., 3.5)) + .04 * sin(T * 23.);
  return vec4f(c.rgb + vec3f(1., .62, .26) * (exp(-d * 13.) * .34 + exp(-d * 4.) * .06) * fl * (1. + u.a.w * .6 * smoothstep(.03, .0, d)), c.a);
}
fn flies(v: vec2f, b: f32) -> vec3f {
  let T = u.a.z;
  var c = vec3f(0.);
  for (var i = 0u; i < 14u; i++) {
    let h = h4(i + 71u);
    let p = vec2f(.17 + .36 * h.x + .02 * sin(T * (.3 + h.z) + h.w * 6.), .60 + .19 * h.y - .03 * sin(T * (.22 + h.w * .4) + h.x * 9.));
    let d = length((v - p) * vec2f(PA, 1.));
    let up = .5 + .5 * sin(T * (.9 + h.y) + h.x * 20.);
    let on = up * up * up;
    let r = .0022 + b * .014 * (.6 + h.z);
    c += vec3f(1., .72, .30) * on * (smoothstep(r, r * .7, d) * mix(1.5 + u.a.w * .5, .26, b) + exp(-d * 90.) * .22 * (1. - b));
  }
  return c;
}

// ── 窗：画面真的在玻璃后面，窗框有厚度，头一动就看得见框的里侧
fn window(w: vec2f, j: f32) -> vec3f {
  let e = u.b.xyz;
  let hw = vec2f(u.c.z, 1.);
  let px = u.b.w * 2. / u.a.y;
  let fit = 2. * u.j.x * vec2f(PA, 1.);
  let mid = vec2f(.5 + u.c.w, .5);
  let lod = log2(max(px * 576. / u.j.x, 1.));
  let sd = rr(w, hw, .07);
  let cp = clamp(w, -hw, hw);
  let far0 = max(sd, 0.);
  // 画面的光漏到四周
  var col = textureSampleLevel(tf, sc, mid + vec2f(cp.x, -cp.y) / fit, 6.5).rgb * (exp(-far0 * 3.4) * .40 + exp(-far0 * 1.1) * .15);
  if (sd > px) { return col; }
  let v = (w - e.xy) / e.z;
  let k1 = 1. + .95 / u.j.y;
  let k2 = 1. + .62 / u.j.y;
  let p1 = w + v * .95;
  let p2 = w + v * .62;
  let u1 = mid + vec2f(p1.x, -p1.y) / (fit * k1);
  let u2 = mid + vec2f(p2.x, -p2.y) / (fit * k2);
  var c = farAt(u1, u.d.y, lod, j);
  // 字幕的影子落在画面上
  let p4 = w - v * .30;
  let uu = vec2f(p4.x / hw.x, -p4.y) * .5 + .5;
  c *= 1. - textureSampleLevel(tu, sc, uu + vec2f(-e.x * .010, .014), 3.2).a * .5 * u.i.z;
  let s = whoAt(u2, u.d.z, lod, j);
  c = c * (1. - s.a) + s.rgb + flies(u2, u.d.z);
  // 窗框的里侧
  let p3 = w + v * .17;
  let s3 = rr(p3, hw, .07);
  if (s3 > 0.) {
    let t = clamp(-sd / (s3 - sd), 0., 1.);
    let c3 = clamp(p3, -hw, hw);
    let lit = textureSampleLevel(tf, sc, mid + vec2f(c3.x, -c3.y) / fit, 5.).rgb;
    c = mix(c, vec3f(.012, .015, .022) + lit * (.12 + .75 * t * t), smoothstep(0., px * 1.5, s3));
  }
  c *= .80 + .20 * smoothstep(0., -.45, sd);
  // 玻璃上的反光，跟着头走
  let g = w.x * .72 + w.y * .5 - e.x * 1.25;
  c += vec3f(.75, .86, 1.) * (smoothstep(.36, .30, abs(g + .95)) * .030 + smoothstep(.075, .05, abs(g + .38)) * .022) * u.i.w;
  let t4 = textureSampleLevel(tu, sc, uu, max(log2(px * 512.), 0.));
  c = c * (1. - t4.a * u.i.z) + t4.rgb * u.i.z * (1. + u.a.w * .2);
  c += vec3f(.80, .90, 1.) * smoothstep(px * 2.2, 0., abs(sd + px)) * (.14 + .34 * smoothstep(-.6, 1., w.y * .7 - w.x * .3)) * u.i.w;
  // 你在看哪儿
  let gd = length(w - u.e.xy);
  let ring = smoothstep(px * 1.7, 0., abs(gd - .082)) * .85 + smoothstep(.011 + px, .011, gd) + smoothstep(.082, 0., gd) * .10;
  c = mix(c, vec3f(1. + u.a.w * .3), min(ring, 1.) * u.e.z);
  return mix(col, c, smoothstep(px, -px, sd));
}

// ── 眼睛
fn iris(a: f32, k: f32) -> vec3f {
  let kk = max(k, 0.);
  let w = (textureSampleLevel(tn, sr, vec2f(a, kk * .07 + .13), 0.).b - .5) * .020 * (.2 + kk);
  let f1 = textureSampleLevel(tn, sr, vec2f(a + w, kk * .018 + .31), 0.).g;
  let f2 = textureSampleLevel(tn, sr, vec2f(a * 2. + w * 2.5, kk * .030 + .57), 0.).g;
  let f3 = textureSampleLevel(tn, sr, vec2f(a + w * 3., kk * .010 + .77), 0.).r;
  let st = smoothstep(.30, .80, f1 * .34 + f2 * .36 + f3 * .30);
  var c = mix(vec3f(.008, .030, .20), vec3f(.03, .26, .95), st);
  c = mix(c, vec3f(.50, .84, 1.), pow(st, 4.) * .80);
  c = mix(c, vec3f(1., .60, .22) * (.25 + st), exp(-kk * 6.5) * .60);
  let co = .25 + .10 * (textureSampleLevel(tn, sr, vec2f(a, .72), 0.).b - .5);
  let kc = (kk - co) / .055;
  c += exp(-kc * kc) * vec3f(.50, .82, 1.) * (.15 + .8 * f2 * f2);
  c *= 1. - smoothstep(.76, 1., kk) * .93;
  return c * smoothstep(-.02, .07, k);
}
fn eye(q: vec2f) -> vec3f {
  let T = u.a.z;
  let o = u.f.xy;
  let R = u.f.z;
  let p = (q - o) / R;
  let l = length(p);
  let px = 2. / u.a.y / R;
  var col = vec3f(0.);
  let g = normalize(vec3f(u.g.xy, 1.));
  if (l < ORB) {
    let n = vec3f(p, sqrt(ORB * ORB - l * l)) / ORB;
    let ux = normalize(cross(vec3f(0., 1., 0.), g));
    let uy = cross(g, ux);
    let d = vec2f(dot(n, ux), dot(n, uy));
    let r = atan2(length(d), dot(n, g)) / asin(1. / ORB);
    let a = atan2(d.y, d.x) / (2. * PI) + .5;
    let k = (r - u.f.w) / (1. - u.f.w);
    var c = vec3f(0.);
    if (r < 1.1) {
      c = iris(a, k) * (.52 + .56 * smoothstep(-.9, .9, dot(d * ORB, vec2f(.45, -.75))));
      c *= smoothstep(1.04, .97, r) * smoothstep(u.f.w - px, u.f.w + px + .015, r) * .85;
    }
    // 眼球的黑亮和边上的蓝光
    let fz = 1. - n.z;
    let fr = fz * fz * fz;
    c += vec3f(.0035, .006, .014) * smoothstep(1., 1.1, r) + vec3f(.06, .22, .95) * fr * (.35 + .65 * smoothstep(-.7, .9, n.y - n.x * .5)) * .95;
    // 角膜上映着正在放的片子
    let m = (n.xy - g.xy / ORB * .9 - vec2f(-.075, .085)) * vec2f(1., 1.06);
    let bend = m * (1. + dot(m, m) * 1.6);
    let sd = rr(bend, vec2f(.142, .084), .016);
    if (sd < .02) {
      let v = bend / vec2f(.142, .084) * .5 + .5;
      let sh = smoothstep(.006, -.006, sd) * u.g.w * .85;
      c = c * (1. - sh * .45) + (textureSampleLevel(tf, sc, vec2f(v.x, 1. - v.y), 2.).rgb * 1.15 * (1. + u.a.w * .4) + vec3f(.10, .16, .26) * smoothstep(.022, 0., -sd)) * sh;
    }
    c += vec3f(.7, .85, 1.) * smoothstep(.05, .02, length(n.xy - vec2f(.30, -.34))) * .10;
    col = c * smoothstep(ORB, ORB - px * 2.5, l);
  }
  // 外面一圈刻度，一直在找你
  let hr = l / ORB;
  let ha = atan2(p.y, p.x) / (2. * PI);
  let pq = px / ORB;
  var hud = smoothstep(pq * 1.4, 0., abs(hr - 1.13)) * .30;
  let tk = abs(fract(ha * 96.) - .5) / 96. * 2. * PI * hr;
  let big = step(.5, 1. - abs(fract(ha * 12.) - .5) * 2. + .5 - .46);
  hud += smoothstep(pq * 1.2, 0., tk - pq * .4) * step(1.17, hr) * step(hr, 1.20 + .022 * big) * (.30 + .35 * big);
  hud += smoothstep(pq * 2.2, pq * .6, abs(hr - 1.29)) * step(fract(ha + T * .035), .16) * .75;
  hud += smoothstep(pq * 2.2, pq * .6, abs(hr - 1.29)) * step(fract(ha + T * .035 + .5), .07) * .75;
  hud += smoothstep(pq * 1.6, 0., abs(hr - 1.36)) * step(fract(ha * 3. - T * .05), .22) * .35;
  col += vec3f(.42, .70, 1.) * hud * u.g.w;
  return col * u.g.z;
}

fn tone(c: vec3f) -> vec3f {
  if (u.a.w > 0.) { return min(max(c, vec3f(0.)), vec3f(1. + u.a.w)); }
  let x = max(c, vec3f(0.));
  return min(x, vec3f(.86)) + .14 * (1. - exp(-max(x - .86, vec3f(0.)) / .14));
}

struct F { @builtin(position) p: vec4f, @location(0) q: vec2f }
@vertex fn vq(@builtin(vertex_index) i: u32) -> F {
  let p = vec2f(f32((i << 1u) & 2u), f32(i & 2u)) * 2. - 1.;
  var o: F;
  o.p = vec4f(p, 0., 1.);
  o.q = vec2f(p.x * u.a.x / u.a.y, p.y);
  return o;
}
@fragment fn fq(f: F) -> @location(0) vec4f {
  let j = ign(floor(f.p.xy));
  var c = vec3f(0.);
  if (u.d.x > .001) { c = window((f.q - u.k.xy) * u.b.w, j) * u.d.x; }
  if (u.g.z > .001) { c += eye(f.q); }
  return vec4f(tone(c) + (j - .5) / 200., 1.);
}

// ── 光点：每一个都从虹膜上出发，飞到画面里自己的位置，再退到自己的远近
struct D { @builtin(position) p: vec4f, @location(0) k: vec2f, @location(1) c: vec3f }
@vertex fn vd(@builtin(vertex_index) i: u32, @builtin(instance_index) n: u32) -> D {
  let T = u.a.z;
  let r = h4(n);
  let nx = u32(u.h.z);
  let uv = (vec2f(f32(n % nx), f32(n / nx)) + .5 + (r.xy - .5) * .7) / u.h.zw;
  // 在画面里：颜色和远近
  let sh = textureSampleLevel(tw, sc, uv, 1.);
  let bg = textureSampleLevel(tf, sc, uv, 1.).rgb;
  let z2 = textureSampleLevel(td, sc, uv, 0.).rg;
  let hid = (n & 1u) == 1u && sh.a > .5;
  var zd = select(z2.r, z2.g, hid);
  let solid = step(.5, sh.a);
  // 摊平时就是原来的画面；立起来以后：人自己亮起来，灯照到远处山上的那圈光收掉，人挡住的地方由后面的景补上
  var cf = select(mix(bg * (1. - sh.a) + sh.rgb, mix(bg, sh.rgb * 1.8 + vec3f(.09, .20, .38), solid), u.h.y), bg * u.h.y * 1.75, hid);
  let lum = dot(cf, vec3f(.33));
  zd += step(.965, zd) * smoothstep(.2, .5, lum) * (r.z * .5 - .2);
  let e0 = vec3f(0., 0., u.j.y);
  let p0 = vec3f((uv.x - .5 - u.c.w) * 2. * u.j.x * PA, (.5 - uv.y) * 2. * u.j.x, 0.);
  let kz = 1. + u.h.y * (zd * 1.25 - .10);
  var x1 = e0 + (p0 - e0) * kz;
  x1 += u.h.y * .010 * vec3f(sin(T * .9 + r.x * 40.), cos(T * .8 + r.y * 40.), sin(T * .7 + r.z * 40.));
  // 在虹膜上
  let ring = r.w < .09;
  let ra = pow(r.z, .62);
  let sa = select((floor(r.x * 512.) + .5 + (r.y - .5) * .4) / 512., r.x + T * (.010 + .02 * r.y), ring);
  let rad = select(u.f.w + (1. - u.f.w) * ra, 1.16 + r.y * r.y * 1.5, ring);
  let th = rad * asin(1. / ORB);
  let g = normalize(vec3f(u.g.xy, 1.));
  let ux = normalize(cross(vec3f(0., 1., 0.), g));
  let uy = cross(g, ux);
  let n3 = g * cos(th) + (ux * cos(2. * PI * sa + PI) + uy * sin(2. * PI * sa + PI)) * sin(th);
  let lift = 1. + .05 * r.y * r.x + .012 * sin(T * 1.3 + r.x * 30.);
  let x0 = vec3f((u.f.xy - u.k.xy + n3.xy * ORB * lift * u.f.z) * u.b.w, 0.);
  let ci = select(iris(sa, ra) * (.10 + .75 * r.y * r.y), vec3f(.16, .42, 1.) * (.22 + .78 * fract(r.x * 97.)) * .8, ring);
  // 路上打个旋，陆续到位
  let t = smoothstep(0., 1., clamp(u.h.x * 1.9 - .9 * (.55 * r.w + .45 * (1. - ra)), 0., 1.));
  let mid = sin(t * PI);
  let an = mid * (r.x - .35) * 2.2;
  var x = mix(x0, x1, t);
  x = vec3f(vec2f(x.x * cos(an) - x.y * sin(an), x.x * sin(an) + x.y * cos(an)) * (1. + mid * .4 * r.y), x.z + mid * (r.y * 2.4 - .5));
  // 投到屏幕上：和窗那边同一个算法，正面看时两边严丝合缝
  let cy = cos(u.c.x); let sy = sin(u.c.x); let cp = cos(u.c.y); let sp = sin(u.c.y);
  let ax = vec3f(cy, 0., -sy);
  let ay = vec3f(sy * sp, cp, cy * sp);
  let az = vec3f(sy * cp, -sp, cy * cp);
  let pv = vec3f(0., 0., u.j.z);
  let cam = pv + ax * u.b.x + ay * u.b.y + az * u.b.z;
  let v = x - cam;
  let L = -dot(v, az);
  let s = u.b.z / max(L, .05);
  let hit = cam + v * s - pv;
  let w = vec2f(dot(hit, ax), dot(hit, ay));
  // 大小：铺满画面时刚好接上；没对上焦的散开、变淡
  let half = u.a.y * .5 / u.b.w;
  let r0 = 2. * u.j.x / u.h.w * mix(1., kz, t) * s * half * .92;
  let ri = u.a.y * (.0011 + .0013 * r.y) * sqrt(u.f.z / .3) * select(1., .8, ring);
  let base = mix(ri, r0, smoothstep(.3, 1., t)) * u.j.w;
  let coc = abs(L - u.i.x) * u.i.y * half * t;
  let size = max(base + coc, .7);
  var al = mix(select(u.l.x, .85, ring), .86, t) * (base * base) / (size * size) * smoothstep(.2, .8, L) * u.d.w * mix(1., .60, smoothstep(0., .25, abs(u.c.x)) * u.h.y);
  al *= mix(1., step(rr(w, vec2f(u.c.z, 1.), .07), 0.), u.i.w);
  var c = mix(ci, cf, smoothstep(.25, .85, t));
  let sw = (zd - u.e.w) / .045;
  c += vec3f(.30, .66, 1.) * exp(-sw * sw) * (.30 + lum) * u.h.y;
  c *= 1. + u.a.w * .8 * smoothstep(.75, 1., dot(c, vec3f(.33)));
  let k = vec2f(f32(i & 1u), f32(i >> 1u)) * 2. - 1.;
  var o: D;
  let nd = (w / u.b.w + u.k.xy) * vec2f(u.a.y / u.a.x, 1.) + k * size * 2. / u.a.xy;
  o.p = vec4f(select(nd, vec2f(9.), al < .004 || L < .2), 0., 1.);
  o.k = k;
  o.c = c * al;
  return o;
}
@fragment fn fd(d: D) -> @location(0) vec4f {
  return vec4f(d.c * smoothstep(1., .25, length(d.k)), 0.);
}
