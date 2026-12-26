// 技术那章的实时 3D（着色器在 reel.wgsl）。由 site.js 快滚到的时候才取。
// WebGPU 优先；屏幕和浏览器都支持 HDR 画布时，月亮、灯、水面的光真的比白色亮。没有 WebGPU 的用 WebGL 2，画出来一样，只是没有 HDR。
// 滚动只决定「走到哪一步」，每一帧要画什么都在 plan() 里由这一步算出来，倒着滚也成立。
const SRC = /*SHADERS*/null;

const clamp = (v, a = 0, b = 1) => Math.min(b, Math.max(a, v)), lerp = (a, b, t) => a + (b - a) * t;
const seg = (p, a, b) => { const t = clamp((p - a) / (b - a)); return t * t * (3 - 2 * t); };
const still = src => { const i = new Image(); i.src = src; return i.decode().then(() => i); };

/** 一张图连同它每次缩一半的样子（虚化、远处都要用）；两套接口都吃画布，自己缩一遍最省事 */
function levels(img, w, h) {
  const out = [];
  for (let from = img; ; w = Math.max(1, w >> 1), h = Math.max(1, h >> 1)) {
    const c = Object.assign(document.createElement('canvas'), { width: w, height: h }), x = c.getContext('2d');
    x.imageSmoothingQuality = 'high';
    x.drawImage(from, 0, 0, w, h);
    out.push(from = c);
    if (w === 1 && h === 1) return out;
  }
}
/** 256×256 的噪声，四个通道粗细不同，左右上下接得上 */
function noise() {
  const n = 256, d = new Uint8Array(n * n * 4), fade = t => t * t * (3 - 2 * t);
  [256, 64, 32, 8].forEach((cells, ch) => {
    const g = Float32Array.from({ length: cells * cells }, Math.random), at = (x, y) => g[(y % cells) * cells + x % cells], k = cells / n;
    for (let y = 0; y < n; y++) for (let x = 0; x < n; x++) {
      const u = x * k, v = y * k, i = u | 0, j = v | 0, a = fade(u - i), b = fade(v - j);
      d[(y * n + x) * 4 + ch] = 255 * lerp(lerp(at(i, j), at(i + 1, j), a), lerp(at(i, j + 1), at(i + 1, j + 1), a), b);
    }
  });
  return d;
}
/** 浮在玻璃前面的那一层：字幕和进度条 */
function panel(A, s) {
  const H = 1024, W = Math.round(H * A), c = Object.assign(document.createElement('canvas'), { width: W, height: H }), x = c.getContext('2d');
  const font = (w, s) => { x.font = `${w} ${s}px -apple-system,BlinkMacSystemFont,"SF Pro SC","PingFang SC","Helvetica Neue","Microsoft YaHei","Noto Sans SC",sans-serif`; };
  const m = W * .10, y = H * .905;
  x.textAlign = 'center'; x.textBaseline = 'middle'; x.fillStyle = '#fff';
  x.shadowColor = 'rgba(0,0,0,.8)'; x.shadowBlur = 14; x.shadowOffsetY = 3;
  font(500, 46 * s); x.fillText('你看，月亮比昨晚近了。', W / 2, H * .79);
  x.shadowBlur = 8; font(600, 23 * s);
  x.textAlign = 'left'; x.fillText('42:10', m, y); x.textAlign = 'right'; x.fillText('-1:16:08', W - m, y);
  const a = m + 92 * s, b = W - m - 122 * s, bar = (to, ink) => { x.fillStyle = ink; x.beginPath(); x.roundRect(a, y - 4 * s, (b - a) * to, 8 * s, 4 * s); x.fill(); };
  bar(1, 'rgba(255,255,255,.32)'); bar(.355, '#fff');
  return c;
}

// ── 两套显卡接口，对外一个样：image / bytes 放图，draw 画一帧
async function webgpu(canvas) {
  const adapter = await navigator.gpu?.requestAdapter({ powerPreference: 'high-performance' }).catch(() => null);
  if (!adapter) return null;
  const device = await adapter.requestDevice().catch(() => null), ctx = device && canvas.getContext('webgpu');
  if (!ctx) return null;
  let format = navigator.gpu.getPreferredCanvasFormat(), hdr = 0;
  if (matchMedia('(dynamic-range: high)').matches) try {
    ctx.configure({ device, format: 'rgba16float', colorSpace: 'srgb', toneMapping: { mode: 'extended' }, alphaMode: 'opaque' });
    if (ctx.getConfiguration?.()?.toneMapping?.mode === 'extended') { format = 'rgba16float'; hdr = .9; }
  } catch { /* 不认这几样的按普通屏画 */ }
  if (!hdr) ctx.configure({ device, format, alphaMode: 'opaque' });
  const broke = new Promise(r => device.addEventListener('uncapturederror', e => { console.warn('reel', e.error.message); r(e.error); }));
  const module = device.createShaderModule({ code: SRC.wgsl }), see = GPUShaderStage.VERTEX | GPUShaderStage.FRAGMENT, tex = [3, 4, 5, 6, 7], views = {};
  const shape = device.createBindGroupLayout({ entries: [{ binding: 0, visibility: see, buffer: {} }, { binding: 1, visibility: see, sampler: {} }, { binding: 2, visibility: see, sampler: {} }, ...tex.map(binding => ({ binding, visibility: see, texture: {} }))] });
  const layout = device.createPipelineLayout({ bindGroupLayouts: [shape] }), one = { srcFactor: 'one', dstFactor: 'one' };
  const make = (v, f, topology, blend) => device.createRenderPipelineAsync({ layout, vertex: { module, entryPoint: v }, fragment: { module, entryPoint: f, targets: [{ format, blend }] }, primitive: { topology } });
  const [quad, dots] = await Promise.all([make('vq', 'fq', 'triangle-list'), make('vd', 'fd', 'triangle-strip', { color: one, alpha: one })]);
  const ub = device.createBuffer({ size: 192, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST }), linear = { magFilter: 'linear', minFilter: 'linear', mipmapFilter: 'linear' };
  const edge = device.createSampler(linear), tile = device.createSampler({ ...linear, addressModeU: 'repeat', addressModeV: 'repeat' });
  let group = null, owed = 0;
  const usage = GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST | GPUTextureUsage.RENDER_ATTACHMENT;
  return {
    hdr, name: 'WebGPU', lost: Promise.race([device.lost, broke]),
    image(slot, list) {
      const t = device.createTexture({ size: [list[0].width, list[0].height], format: 'rgba8unorm', mipLevelCount: list.length, usage });
      list.forEach((source, mipLevel) => device.queue.copyExternalImageToTexture({ source }, { texture: t, mipLevel, premultipliedAlpha: true }, [source.width, source.height]));
      views[slot]?.texture.destroy(); views[slot] = { texture: t, view: t.createView() }; group = null;
    },
    bytes(slot, data, n) {
      const t = device.createTexture({ size: [n, n], format: 'rgba8unorm', usage });
      device.queue.writeTexture({ texture: t }, data, { bytesPerRow: n * 4 }, [n, n]);
      views[slot] = { texture: t, view: t.createView() }; group = null;
    },
    draw(u, count) {
      group ??= device.createBindGroup({ layout: shape, entries: [{ binding: 0, resource: { buffer: ub } }, { binding: 1, resource: edge }, { binding: 2, resource: tile }, ...tex.map(binding => ({ binding, resource: views[binding].view }))] });
      device.queue.writeBuffer(ub, 0, u);
      const e = device.createCommandEncoder(), p = e.beginRenderPass({ colorAttachments: [{ view: ctx.getCurrentTexture().createView(), loadOp: 'clear', clearValue: [0, 0, 0, 1], storeOp: 'store' }] });
      p.setBindGroup(0, group);
      p.setPipeline(quad); p.draw(3);
      if (count) { p.setPipeline(dots); p.draw(4, count); }
      p.end();
      device.queue.submit([e.finish()]);
      owed++; device.queue.onSubmittedWorkDone().catch(() => {}).then(() => { owed--; });
    },
    busy: () => owed > 1,
    end() { device.destroy(); },
  };
}
function webgl(canvas) {
  const g = canvas.getContext('webgl2', { alpha: false, antialias: false, powerPreference: 'high-performance' });
  if (!g || !SRC.gl) return null;
  const units = {};
  const link = (v, f) => {
    const p = g.createProgram();
    for (const [kind, code] of [[g.VERTEX_SHADER, v], [g.FRAGMENT_SHADER, f]]) { const s = g.createShader(kind); g.shaderSource(s, code); g.compileShader(s); g.attachShader(p, s); }
    g.linkProgram(p);
    if (!g.getProgramParameter(p, g.LINK_STATUS)) { console.warn('reel', g.getProgramInfoLog(p) || g.getAttachedShaders(p).map(s => g.getShaderInfoLog(s)).join('\n')); return null; }
    g.useProgram(p);
    for (let i = 0; i < g.getProgramParameter(p, g.ACTIVE_UNIFORM_BLOCKS); i++) g.uniformBlockBinding(p, i, 0);
    for (let i = 0; i < g.getProgramParameter(p, g.ACTIVE_UNIFORMS); i++) { const { name } = g.getActiveUniform(p, i), m = /binding_(\d)_/.exec(name), at = g.getUniformLocation(p, name); if (m && at) g.uniform1i(at, +m[1]); }
    return p;
  };
  const quad = link(SRC.gl.vq, SRC.gl.fq), dots = link(SRC.gl.vd, SRC.gl.fd);
  if (!quad || !dots) return null;
  const ub = g.createBuffer();
  g.bindBufferBase(g.UNIFORM_BUFFER, 0, ub);
  g.bufferData(g.UNIFORM_BUFFER, 192, g.DYNAMIC_DRAW);
  g.bindVertexArray(g.createVertexArray());
  g.blendFunc(g.ONE, g.ONE);
  g.pixelStorei(g.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true);
  g.pixelStorei(g.UNPACK_COLORSPACE_CONVERSION_WEBGL, g.NONE);
  const put = (slot, wrap, min) => { g.activeTexture(g.TEXTURE0 + slot); units[slot] ??= g.createTexture(); g.bindTexture(g.TEXTURE_2D, units[slot]); for (const [k, v] of [[g.TEXTURE_WRAP_S, wrap], [g.TEXTURE_WRAP_T, wrap], [g.TEXTURE_MAG_FILTER, g.LINEAR], [g.TEXTURE_MIN_FILTER, min]]) g.texParameteri(g.TEXTURE_2D, k, v); };
  return {
    hdr: 0, name: 'WebGL 2', lost: new Promise(r => canvas.addEventListener('webglcontextlost', r, { once: true })),
    image(slot, list) { put(slot, g.CLAMP_TO_EDGE, list.length > 1 ? g.LINEAR_MIPMAP_LINEAR : g.LINEAR); list.forEach((c, i) => g.texImage2D(g.TEXTURE_2D, i, g.RGBA8, g.RGBA, g.UNSIGNED_BYTE, c)); g.texParameteri(g.TEXTURE_2D, g.TEXTURE_MAX_LEVEL, list.length - 1); },
    bytes(slot, data, n) { put(slot, g.REPEAT, g.LINEAR); g.pixelStorei(g.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false); g.texImage2D(g.TEXTURE_2D, 0, g.RGBA8, n, n, 0, g.RGBA, g.UNSIGNED_BYTE, data); g.pixelStorei(g.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true); },
    draw(u, count) {
      g.viewport(0, 0, canvas.width, canvas.height);
      g.bufferSubData(g.UNIFORM_BUFFER, 0, u);
      g.disable(g.BLEND); g.useProgram(quad); g.drawArrays(g.TRIANGLES, 0, 3);
      if (count) { g.enable(g.BLEND); g.useProgram(dots); g.drawArraysInstanced(g.TRIANGLE_STRIP, 0, 4, count); }
    },
    end() { g.getExtension('WEBGL_lose_context')?.loseContext(); },
  };
}

export default async function reel(root, fail) {
  const $ = s => root.querySelector(s), stage = $('.reel-stage');
  let canvas = $('canvas'), alive = true, raf = 0;
  const stop = why => { if (!alive) return; alive = false; cancelAnimationFrame(raf); clearTimeout(late); fail(why); }, late = setTimeout(stop, 15000, '等太久了');
  const art = Promise.all(['win-far-2.webp', 'win-who-2.webp', 'win-depth-3.png'].map(n => still('/img/' + n)));
  let gpu = await webgpu(canvas).catch(() => null);
  if (!alive) return;
  if (!gpu) {
    // 画布一旦给过 WebGPU 就不能再给 WebGL：换一块新的
    const fresh = canvas.cloneNode();
    canvas.replaceWith(fresh); canvas = fresh;
    gpu = webgl(canvas);
  }
  const pics = await art.catch(() => null);
  if (!alive) return;
  if (!gpu || !pics) return stop(gpu ? '图没取到' : '没有能用的显卡接口');
  gpu.lost.then(e => stop(e?.message || '显卡断开了'));
  // 一样一样来，中间让一让：这时候人多半正在滚
  const rest = () => new Promise(r => setTimeout(r, 8));
  for (const job of [() => gpu.image(3, levels(pics[0], 2048, 1152)), () => gpu.image(4, levels(pics[1], 2048, 1152)), () => gpu.image(7, [levels(pics[2], 1024, 576)[0]]), () => gpu.bytes(5, noise(), 256)]) { await rest(); if (!alive) return; job(); }

  // ── 版面
  let NX, NY, COUNT;
  const grid = n => { NX = n; NY = Math.round(n * 9 / 16); COUNT = NX * NY; for (const e of root.querySelectorAll('[data-count]')) e.textContent = COUNT.toLocaleString('en-US'); };
  grid(+root.dataset.dots || (innerWidth > 1068 && gpu.name === 'WebGPU' ? 1024 : 640));
  for (const e of document.querySelectorAll('[data-api]')) e.textContent = gpu.name;
  let W = 1, H = 1, asp = 1, A = 1.7, top = 0, run = 1, scale = +root.dataset.scale || 1, tall = false, shot = '';
  const bar = document.getElementById('bar'), says = [...root.querySelectorAll('.reel-say')];
  let fit = .7, up = 0, eyeR = .28, eyeY = 0;
  function measure() {
    W = stage.clientWidth; H = stage.clientHeight; asp = W / H; tall = asp < .95;
    // 顶栏和底下那段字占掉的让开，剩下的地方放窗；竖着的屏幕，眼睛也放在字的上面
    const nav = (bar?.offsetHeight ?? 48) + 14, free = Math.max(120, says[2].offsetTop - 18 - nav), sky = Math.max(120, says[0].offsetTop - 14 - nav);
    top = root.getBoundingClientRect().top + scrollY; run = Math.max(1, root.offsetHeight - H);
    const a = clamp(W * .92 / free, 1.06, 16 / 9);
    fit = Math.min(free / H, W * .92 / a / H, .76); up = 1 - 2 * (nav + free / 2) / H;
    // 刻度圈的半径是虹膜的 2.95 倍
    eyeR = tall ? Math.min(asp / 2.98, sky / H / 2.95) : Math.min(.285, (H - nav - 20) / H / 2.95); eyeY = tall ? 1 - 2 * (nav + sky / 2) / H : 1 - 2 * (nav + (H - nav) / 2) / H;
    // 字幕按屏幕上看起来的大小来画：手机约 16 px，电脑约 23 px
    const s = (tall ? 16 : clamp(H * .027, 13, 25)) * 1024 / 46 / (fit * H), id = a.toFixed(2) + s.toFixed(2);
    A = a;
    if (id !== shot) { shot = id; const p = panel(a, s); gpu.image(6, levels(p, p.width, p.height)); }
    size();
  }
  function size() {
    // 像素太多的大屏按总量封顶；跟不上的设备再往下降
    const d = Math.min(devicePixelRatio || 1, 2), k = Math.min(1, Math.sqrt(2.8e6 / (W * H * d * d))) * scale;
    const w = Math.max(2, Math.round(W * d * k)), h = Math.max(2, Math.round(H * d * k));
    if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; }
  }

  // ── 头和眼睛：鼠标、手指、歪手机，没人动的时候自己动
  const now = { x: 0, y: 0, hx: 0, hy: 0, who: 1 }, to = { x: .3, y: .1, hx: 0, hy: 0 };
  let held = 0, tilt = false, glance = 0, at = 0;
  const point = (x, y, stay) => { const r = stage.getBoundingClientRect(); to.x = (x - r.left) / r.width * 2 - 1; to.y = 1 - (y - r.top) / r.height * 2; if (!tilt) { to.hx = clamp(to.x * 1.15, -1, 1); to.hy = clamp(to.y * 1.15, -1, 1); } held = performance.now() + stay; };
  stage.addEventListener('pointermove', e => { if (e.pointerType === 'mouse') point(e.clientX, e.clientY, 4000); }, { passive: true });
  for (const k of ['touchstart', 'touchmove']) stage.addEventListener(k, e => point(e.touches[0].clientX, e.touches[0].clientY, 1500), { passive: true });
  const lean = $('.reel-lean'), O = window.DeviceOrientationEvent;
  if (lean && O && matchMedia('(hover: none)').matches) {
    lean.hidden = false;
    lean.addEventListener('click', async () => {
      // iPhone 要问一次「动作与方向」，只有点了这颗键才问
      // 没给的把键收起来：再点也不会再问，留着像坏了
      if (O.requestPermission && await O.requestPermission().catch(() => '') !== 'granted') { lean.hidden = true; return measure(); }
      let home = null;
      addEventListener('deviceorientation', e => {
        if (e.gamma == null) return;
        // iPad 的 screen.orientation.angle 是拿横着当 0 度的，和传感器差 90 度；window.orientation 两种都拿竖着当 0 度
        const { sin: s, cos: c, PI } = Math, [a, b, g, q] = [e.alpha ?? 0, e.beta, e.gamma, window.orientation ?? screen.orientation?.angle ?? 0].map(v => v * PI / 180);
        const X = [c(a) * c(g) - s(a) * s(b) * s(g), s(a) * c(g) + c(a) * s(b) * s(g), -c(b) * s(g)], Y = [-s(a) * c(b), c(a) * c(b), s(b)], N = [c(a) * s(g) + s(a) * s(b) * c(g), s(a) * s(g) - c(a) * s(b) * c(g), c(b) * c(g)];
        // home：一开始屏幕正对着的方向，也就是头在哪儿。换了姿势，慢慢跟过去（App 里也是这样）
        home = home ? home.map((v, i) => v + (N[i] - v) * .006) : N;
        const at = A => home.reduce((t, v, i) => t + v * A[i], 0) / s(PI / 12), x = at(X), y = at(Y);
        tilt = true; to.hx = clamp(x * c(q) - y * s(q), -1, 1); to.hy = clamp(x * s(q) + y * c(q), -1, 1);
      });
      lean.hidden = true; measure();
    });
  }

  // ── 每一步是什么样子
  const u = new Float32Array(48), EZ = 3.2, M = 1.12, last = [];
  const say = (i, v) => { v = Math.round(v * 100) / 100; if (last[i] !== v) { last[i] = v; says[i].style.setProperty('--o', v); says[i].classList.toggle('in', v > .5); } };
  function plan(p, t) {
    const dive = seg(p, .15, .36), form = clamp((p - .205) / .215), deep = seg(p, .45, .56), solid = seg(p, .80, .88), crisp = seg(p, .83, .895);
    const turn = tall ? .74 : 1, swing = (seg(p, .47, .59) * -.56 + seg(p, .60, .73) * 1.06 + seg(p, .75, .845) * -.50) * turn, out = seg(p, .46, .57) * (1 - seg(p, .74, .85));
    const small = 1 - (tall ? .26 : .11) * seg(p, .2, .3) * (1 - seg(p, .78, .87)), VH = lerp(1 / (fit * small), tall ? 1.60 / asp : 1.92, out);
    // 眼睛：一开始在旁边，扎进去的时候正过来
    const R = eyeR * Math.exp(dive * dive * 3.7), ox = (tall ? 0 : asp * .335) * (1 - dive), oy = eyeY * (1 - dive);
    const lx = clamp((now.x * asp - ox) * .55, -.62, .62) * (1 - dive), ly = clamp((now.y - oy) * .55, -.5, .5) * (1 - dive);
    const ready = seg(p, .885, .93), calmHead = lerp(.55, 1, ready) * lerp(1, .25, solid * (1 - ready)), hx = now.hx * calmHead, hy = now.hy * calmHead;
    // 没人管的时候，视线在人和月亮之间来回
    const v = 1 / fit, w = [now.x * asp * v, (now.y - up) * v], mid = .5 - .025;
    const spot = (x, y) => [(x - mid) * 2 * M * 16 / 9, (.5 - y) * 2 * M], who = spot(.29, .60), moon = spot(.665, .345);
    const idle = t * 1000 > held, aim = idle ? (Math.floor(t / 3.6) % 2 ? moon : who) : w;
    glance = lerp(glance, aim[0], .1); at = lerp(at, aim[1], .1);
    const near = Math.abs(glance - who[0] + hx * .12) < .42 && Math.abs(at - who[1]) < .75;
    now.who = lerp(now.who, near ? 1 : 0, .09);
    const scan = p < .62 ? lerp(-.2, 1.25, clamp((p - .47) / .14)) : lerp(1.25, -.2, clamp((p - .63) / .13));
    const focus = lerp(EZ, lerp(4.9, 8.2, 1 - now.who), out);
    u.set([canvas.width, canvas.height, t, gpu.hdr,
      hx * .85 * (1 - out * .4), hy * .60 * (1 - out * .4), EZ + out * 2.9, VH,
      swing, out * (tall ? .30 : .17), A, -.025,
      crisp, now.who * ready, (1 - now.who) * ready, 1 - seg(p, .855, .91),
      glance, at, seg(p, .90, .95) * .9, scan,
      ox, oy, R, .36 + .018 * Math.sin(t * .9) + .012 * Math.sin(t * 2.3) + dive * .10,
      lx, ly, 1 - seg(p, .335, .352), (1 - seg(p, .15, .22)),
      form, deep, NX, NY,
      focus, .0042 * out, crisp, solid,
      M, EZ, -1.15 * out, tall ? 1.10 : 1,
      0, up * seg(p, .22, .34), 0, 0,
      Math.min(.85, 2.1 * R * R / (COUNT * 6.3e-6)), 0, 0, 0]);
    say(0, 1 - seg(p, .11, .17)); say(1, seg(p, .50, .56) * (1 - seg(p, .73, .79))); say(2, seg(p, .90, .955));
    return p < .92 ? COUNT : 0;
  }

  // ── 一帧一帧
  let t0 = 0, prev = 0, slow = 0, n = 0, tune = !root.dataset.scale;
  const tried = [];
  const frame = ms => {
    raf = requestAnimationFrame(frame);
    // 显卡手上还有两帧没画完：这一帧不画。Safari 的 WebGPU 不等显卡画完就要下一帧，一直塞给它，画面只会越来越滞后，也看不出跟不上
    if (gpu.busy?.()) return;
    t0 ||= ms;
    const dt = ms - prev; prev = ms;
    // 跟不上就降一档画布，再不行降光点。降了也没变快的（低电量模式只给 30 帧）换回来，不再动
    if (tune && dt < 200) {
      // 刚换档的头十帧常常卡一下，不算
      if (++n > 10) slow = lerp(slow || dt, dt, .05);
      if (n > 60 && (slow > 23 || tried.length)) {
        // 试过的几档都记着：够快了就停在这一档；都试完了留最快的，差不多快就留画质好的（低电量模式怎么降都是 30 帧，会回到原样）
        tried.push([slow, scale, NX]);
        if (slow <= 23) tune = false;
        else if (scale > .55) { scale *= .8; size(); }
        else if (tried.at(-2)?.[2] === NX && NX > 480) grid(480);
        else { const [, k, dots] = tried.reduce((a, b) => b[0] < a[0] * .93 ? b : a); scale = k; grid(dots); size(); tune = false; }
        n = 0; slow = 0;
      }
    }
    const t = (ms - t0) / 1000, p = root.dataset.at ? +root.dataset.at : clamp((scrollY - top) / run);
    if (ms > held) {
      to.x = Math.sin(t * .53) * .55 + Math.sin(t * 1.31) * .18; to.y = Math.cos(t * .41) * .35;
      if (!tilt) { to.hx = Math.sin(t * .62) * .85; to.hy = Math.cos(t * .47) * .55; }
    }
    const k = 1 - Math.pow(.90, Math.min(dt, 50) / 16.7);
    for (const i of ['x', 'y', 'hx', 'hy']) now[i] += (to[i] - now[i]) * k * (i.length > 1 ? .8 : 1.25);
    gpu.draw(u, plan(p, t));
  };
  measure();
  let again = 0;
  new ResizeObserver(() => { clearTimeout(again); again = setTimeout(() => alive && measure(), 80); }).observe(document.body);
  new IntersectionObserver(l => { cancelAnimationFrame(raf); raf = 0; if (alive && l.at(-1).isIntersecting) { prev = performance.now(); n = 0; raf = requestAnimationFrame(frame); } }).observe(stage);
  clearTimeout(late);
  root.classList.add('ready');
}
