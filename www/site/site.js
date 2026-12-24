// www.cuven.us 的动效。没有脚本时：文字都在，视频换成封面图，看影片的按钮是普通链接。
(() => {
  const $ = (s, r = document) => r.querySelector(s), $$ = (s, r = document) => [...r.querySelectorAll(s)];
  const calm = matchMedia('(prefers-reduced-motion: reduce)'), phone = matchMedia('(max-width: 734px)');
  const save = navigator.connection?.saveData === true;
  const clamp = v => Math.min(1, Math.max(0, v));
  document.documentElement.classList.add('js');
  /** 影片在 /film/ 下的文件夹：换了片子就换名字，存着的旧的不会混进来 */
  const FILMS = { max: 'max-45', cloud: 'cloud-1' };

  // ── 随滚动走的几处：位置只在版面变了的时候量一次，滚动时只算数
  const bar = $('#bar'), scenes = $$('[data-scene]').map(el => ({ el, kind: el.dataset.scene, last: {} }));
  const darks = $$('[data-dark],.portal').map(el => ({ el, wide: el.classList.contains('portal') })), parts = $$('.bar-links a[href^="#"]').map(a => ({ a, el: $(a.hash) }));
  // 浏览器认得滚动时间线的话，开场的淡出、标题的浮动写在 CSS 里，这里不管
  const native = !calm.matches && CSS.supports('animation-timeline: scroll()');
  let vh = innerHeight, nav = 52, tick = 0;
  const top = el => el.getBoundingClientRect().top + scrollY;
  function measure() {
    vh = innerHeight; nav = bar.offsetHeight;
    for (const s of scenes) {
      s.top = top(s.el); s.h = s.el.offsetHeight;
      const t = $('.title', s.el);
      // 标题自己的位置：量的时候把「浮上来」的那段位移去掉
      if (t) { s.el.style.setProperty('--rise', 0); s.el.classList.add('flat'); s.last = {}; const h = $('h2', t); s.say = top(h); s.sayH = h.offsetHeight; s.el.classList.remove('flat'); }
    }
    for (const d of darks) { d.top = top(d.el); d.h = d.el.offsetHeight; }
    for (const p of parts) p.top = top(p.el);
    draw();
  }
  function set(s, k, v) { v = Math.round(v * 1000) / 1000; if (s.last[k] !== v) s.el.style.setProperty(k, s.last[k] = v); }
  function draw() {
    tick = 0;
    const y = scrollY;
    for (const s of scenes) {
      if (s.top > y + vh * 1.2 || s.top + s.h < y - vh * .2) continue;
      if (s.kind === 'hero') { if (!native) set(s, '--p', clamp(y / (vh * .72))); }
      else if (!phone.matches) {
        // 进来时标题走得比画面快一点，越来越慢，到位时正好和滚动一样快
        const enter = clamp((y + vh - s.top) / (vh - nav)), at = s.say - y;
        if (!calm.matches && !native) set(s, '--rise', (1 - enter) ** 2);
        // 标题在的时候压暗一点，走了就把画面还给你
        set(s, '--shade', clamp((at + s.sayH * .6) / (vh * .42)));
      }
    }
    bar.classList.toggle('off', y > 4);
    bar.classList.toggle('dark', darks.some(d => !(d.wide && phone.matches) && d.top <= y + nav && d.top + d.h > y + nav / 2));
    let now = null;
    for (const p of parts) if (p.top <= y + vh * .45) now = p;
    for (const p of parts) if ((p === now) !== p.a.hasAttribute('aria-current')) p === now ? p.a.setAttribute('aria-current', 'true') : p.a.removeAttribute('aria-current');
  }
  const ask = () => { tick ||= requestAnimationFrame(draw); };
  addEventListener('scroll', ask, { passive: true });
  let again = 0;
  new ResizeObserver(() => { clearTimeout(again); again = setTimeout(measure, 60); }).observe(document.body);
  addEventListener('resize', () => { clearTimeout(again); again = setTimeout(measure, 60); });
  measure();

  // ── 技术那章的实时 3D：显卡接口开得起来才换上（reel.js 快滚到时才取），出了岔子换回下面那扇窗
  const reel = $('[data-reel]'), root = document.documentElement;
  if (reel && !calm.matches && !save && (navigator.gpu || document.createElement('canvas').getContext('webgl2'))) {
    root.classList.add('gl');
    // 换回那扇窗：页面一下矮了五屏，正看着的把窗挪到眼前，已经滑过去的留在原处
    const back = e => {
      if (e) console.warn('reel', e);
      const box = reel.getBoundingClientRect(), next = $('.stats'), was = next.getBoundingClientRect().top;
      root.style.overflowAnchor = 'none'; root.classList.remove('gl');
      const by = box.bottom <= 0 ? next.getBoundingClientRect().top - was : box.top < 0 ? $('.lens').getBoundingClientRect().top - nav - 24 : 0;
      if (by) scrollBy({ top: by, behavior: 'instant' });
      requestAnimationFrame(() => requestAnimationFrame(() => { root.style.overflowAnchor = ''; }));
    };
    const soon = new IntersectionObserver(l => { if (l.some(e => e.isIntersecting)) { soon.disconnect(); import('/reel.js').then(m => m.default(reel, back)).catch(back); } }, { rootMargin: '220% 0px' });
    soon.observe(reel);
  }

  // ── 技术那章的窗：鼠标（手指）当作头和眼睛。画面在玻璃后面跟着走，字幕浮在前面反着走；盯着人，景就虚，盯着景，人就虚
  for (const el of calm.matches ? [] : $$('[data-lens]')) {
    const view = $('.lens-view', el), WHO = [.29, .57], MOON = [.665, .345];
    let raf = 0, held = 0, t0 = 0, box = null, look = '';
    const now = { hx: 0, hy: 0, gx: .3, gy: .6 }, to = { ...now }, last = {};
    /** 图上的位置换成框里的位置：框比图窄的时候两边裁掉了一些（见 .lens-pic img 的 object-position），图又比框大一圈（inset:-7%） */
    const at = ([x, y]) => { const f = Math.min(1, box.width / box.height / (16 / 9)); return [((x - (1 - f) * .45) / f - .5) * 1.14 + .5, (y - .5) * 1.14 + .5]; };
    const frame = t => {
      raf = requestAnimationFrame(frame);
      t0 ||= t;
      const s = (t - t0) / 1000;
      if (t > held) {
        const [gx, gy] = at(Math.floor(s / 3.8) % 2 ? MOON : WHO);
        to.gx = gx + Math.sin(s * 1.9) * .008; to.gy = gy + Math.cos(s * 2.3) * .01;
        to.hx = Math.sin(s * .62) * .9; to.hy = Math.cos(s * .47) * .55;
      }
      for (const k in now) {
        now[k] += (to[k] - now[k]) * (k[0] === 'g' ? .11 : .07);
        const v = Math.round(now[k] * 1000) / 1000;
        if (last[k] !== v) el.style.setProperty('--' + k, last[k] = v);
      }
      const [wx, wy] = at(WHO), which = Math.abs(now.gx - wx) < .13 && Math.abs(now.gy - wy) < .27 ? 'who' : 'far';
      if (which !== look) el.dataset.look = look = which;
    };
    const move = e => {
      box = view.getBoundingClientRect();
      to.gx = clamp((e.clientX - box.left) / box.width); to.gy = clamp((e.clientY - box.top) / box.height);
      to.hx = to.gx * 2 - 1; to.hy = to.gy * 2 - 1;
      held = performance.now() + (e.pointerType === 'mouse' ? 1e9 : 1600);
    };
    view.addEventListener('pointermove', move, { passive: true });
    view.addEventListener('pointerdown', move, { passive: true });
    for (const k of ['pointerleave', 'pointercancel']) view.addEventListener(k, () => { held = Math.min(held, performance.now() + 900); });
    new IntersectionObserver(l => {
      cancelAnimationFrame(raf); raf = 0;
      if (l.at(-1).isIntersecting) { box = view.getBoundingClientRect(); raf = requestAnimationFrame(frame); }
      el.classList.toggle('live', !!raf);
    }, { threshold: .2 }).observe(view);
  }

  // ── 开场：合着的手机掀开、立起来，只放一次；放不了（低电量模式不许自动播放）、不是从头看的，直接用静帧
  const opening = $('.opening');
  if (opening) {
    const done = () => $('.device img.sharp').decode().catch(() => {}).then(() => opening.remove());
    if (scrollY > 40 || calm.matches || save) done();
    else {
      opening.addEventListener('ended', done, { once: true });
      $('source:last-of-type', opening).addEventListener('error', done, { once: true });
      opening.play().catch(done);
      setTimeout(() => { if (!opening.currentTime) done(); }, 5000);
    }
  }

  // ── 视频：快到了才下载，看得见才放，放完停在最后一帧
  const RING = '<svg viewBox="0 0 44 44" aria-hidden="true"><circle class="track" cx="22" cy="22" r="19"/><circle class="ring" cx="22" cy="22" r="19" pathLength="100"/><path class="i-pause" d="M16.5 15h3.6v14h-3.6zM23.9 15h3.6v14h-3.6z"/><path class="i-play" d="M18 14.6l12 7.4-12 7.4z"/><path class="i-again" d="M28.6 18.2A8 8 0 1 0 30 22M29.2 13.6v4.9h-4.9"/></svg>';
  const SAY = { playing: '暂停', paused: '播放', ended: '重新播放' };
  const clips = new Map();
  /** 有的片子横着、竖着各拍了一版（data-tall）：窗口是竖的就放竖的那一版。文件名后面多一个 -t */
  const upright = matchMedia('(max-aspect-ratio: 9/10)');
  for (const v of $$('video.clip')) {
    const box = v.parentElement, c = { v, box, seen: 0, by: false, get name() { return v.dataset.clip + ('tall' in v.dataset && upright.matches ? '-t' : ''); } };
    if (v.dataset.at) box.style.setProperty('--at', v.dataset.at);
    c.cover = Object.assign(new Image(), { className: 'cover', alt: '', decoding: 'async', loading: 'lazy' });
    c.cover.src = `/clip/${c.name}.webp`;
    v.after(c.cover);
    v.loop = 'loop' in v.dataset;
    v.disablePictureInPicture = true;
    c.ctl = Object.assign(document.createElement('button'), { type: 'button', className: 'ctl', innerHTML: RING });
    box.append(c.ctl);
    const what = (box.closest('figure')?.querySelector('b') ?? box.closest('.portal,.tech-side')?.querySelector('h2,h3') ?? $('.tech-mid h3')).textContent;
    const is = s => { c.ctl.dataset.is = s; c.ctl.setAttribute('aria-label', `${SAY[s]}：${what}`); };
    is('paused');
    c.go = () => { load(c); if (v.ended) v.currentTime = 0; v.play().then(() => box.classList.add('on'), () => { is('paused'); c.ctl.classList.add('ready'); }); };
    c.ctl.addEventListener('click', () => { c.by = true; if (v.paused || v.ended) { c.stop = false; c.go(); } else { c.stop = true; v.pause(); } });
    v.addEventListener('playing', () => { is('playing'); ring(c); if (v.src.endsWith('-x.mp4')) $('.glow-say').hidden = false; });
    v.addEventListener('pause', () => is(v.ended ? 'ended' : 'paused'));
    v.addEventListener('emptied', () => is('paused'));
    v.addEventListener('ended', () => is('ended'));
    v.addEventListener('loadeddata', () => c.ctl.classList.add('ready'));
    v.addEventListener('error', () => { if (!v.src) return; if (FINE && !c.plain) { c.plain = true; load(c); if (c.seen) c.go(); return; } box.classList.remove('on'); });
    clips.set(v, c);
    if (calm.matches || save) c.ctl.classList.add('ready');
  }
  // 认得 HEVC 十比特的给那一份：一半大小，暗处的过渡也更匀；放不出来的换回 H.264
  const FINE = !!document.createElement('video').canPlayType('video/mp4; codecs="hvc1.2.4.L123.B0"');
  const GLOW = FINE && matchMedia('(dynamic-range: high)').matches;   // 屏幕能比白更亮：亮度那段换成真 HDR 的
  function load(c) { if (!c.v.src || c.v.error) { c.v.src = `/clip/${c.name}${!FINE || c.plain ? '' : GLOW && 'glow' in c.v.dataset ? '-x' : '-h'}.mp4`; c.v.load(); } }
  // 转了屏、开合了 iPhone Duo：横的换成竖的，竖的换成横的，正在放的接着放
  upright.addEventListener('change', () => {
    for (const c of clips.values()) {
      if (!('tall' in c.v.dataset)) continue;
      c.cover.src = `/clip/${c.name}.webp`;
      if (!c.v.src) continue;
      const on = !c.v.paused, at = c.v.ended ? 0 : c.v.currentTime;
      c.box.classList.remove('on');
      c.v.removeAttribute('src');
      load(c);
      c.v.addEventListener('loadedmetadata', () => { c.v.currentTime = Math.min(at, c.v.duration || 0); if (on) c.go(); }, { once: true });
    }
  });
  function ring(c) { cancelAnimationFrame(c.tick); if (c.v.paused) return; c.ctl.style.setProperty('--t', clamp(c.v.currentTime / (c.v.duration || 1))); c.tick = requestAnimationFrame(() => ring(c)); }
  const auto = () => !calm.matches && !save;
  const near = new IntersectionObserver(l => { for (const e of l) if (e.isIntersecting && auto()) { load(clips.get(e.target)); near.unobserve(e.target); } }, { rootMargin: '70% 20%' });
  const watch = new IntersectionObserver(l => {
    for (const e of l) {
      const c = clips.get(e.target);
      if (e.intersectionRatio >= .5) { if (auto() && !c.stop && !document.hidden && (c.v.paused || c.v.ended) && !(c.v.ended && c.seen)) { c.seen = 1; c.go(); } }
      else if (!e.isIntersecting) { c.seen = 0; if (!c.v.paused) c.v.pause(); }
    }
  }, { threshold: [0, .5] });
  // 三十来段视频，看过的都留着的话手机内存撑不住：离开三屏以外就放掉，滚回来再从缓存里取
  const far = new IntersectionObserver(l => {
    for (const e of l) {
      const v = e.target, c = clips.get(v);
      if (e.isIntersecting || !v.src) continue;
      v.pause();
      c.box.classList.remove('on');
      if (auto()) c.ctl.classList.remove('ready');
      c.seen = 0;
      v.removeAttribute('src');
      v.load();
      near.observe(v);
    }
  }, { rootMargin: '300% 100%' });
  for (const v of clips.keys()) { near.observe(v); watch.observe(v); far.observe(v); }
  document.addEventListener('visibilitychange', () => { for (const c of clips.values()) if (document.hidden) { if (!c.v.paused) { c.v.pause(); c.back = true; } } else if (c.back && !theater.open) { c.back = false; c.go(); } });

  // ── 自己画的卡片：看得见才动
  const arts = new IntersectionObserver(l => { for (const e of l) e.target.classList.toggle('on', e.isIntersecting && !calm.matches); }, { threshold: .35 });
  for (const e of $$('.art')) arts.observe(e);

  // ── 横滑的卡片：两颗箭头，一次一张
  for (const g of $$('[data-gallery]')) {
    const rail = $('.rail', g), cards = $$('li', rail), row = document.createElement('div');
    row.className = 'paddles';
    row.innerHTML = '<button type="button" aria-label="上一张"><svg viewBox="0 0 10 16" aria-hidden="true"><path d="M8 2L2 8l6 6"/></svg></button><button type="button" aria-label="下一张"><svg viewBox="0 0 10 16" aria-hidden="true"><path d="M2 2l6 6-6 6"/></svg></button>';
    g.append(row);
    const [prev, next] = row.children, step = () => cards[1] ? cards[1].offsetLeft - cards[0].offsetLeft : rail.clientWidth;
    const sync = () => { const end = rail.scrollWidth - rail.clientWidth; row.hidden = end < 8; prev.disabled = rail.scrollLeft < 8; next.disabled = rail.scrollLeft > end - 8; };
    const move = d => rail.scrollTo({ left: Math.round(rail.scrollLeft / step() + d) * step(), behavior: calm.matches ? 'auto' : 'smooth' });
    prev.addEventListener('click', () => move(-1));
    next.addEventListener('click', () => move(1));
    rail.addEventListener('scroll', sync, { passive: true });
    new ResizeObserver(sync).observe(rail);
    sync();
  }

  // ── 几处文字浮上来一次
  const rise = new IntersectionObserver(l => { for (const e of l) if (e.isIntersecting) { e.target.classList.add('seen'); rise.unobserve(e.target); } }, { threshold: .2, rootMargin: '0px 0px -8%' });
  for (const e of $$('.rise')) rise.observe(e);

  // ── 菜单（手机）
  const more = $('.bar-more');
  const menu = on => { bar.classList.toggle('open', on); more.setAttribute('aria-expanded', on); more.setAttribute('aria-label', on ? '关闭菜单' : '打开菜单'); };
  more.addEventListener('click', () => menu(!bar.classList.contains('open')));
  $('.bar-links').addEventListener('click', e => { if (e.target.closest('a')) menu(false); });
  addEventListener('keydown', e => { if (e.key === 'Escape') menu(false); });

  // ── 看完整影片：盖满屏幕放。放不出来的浏览器照链接去单独的那一页
  const theater = $('.theater'), film = $('video', theater);
  let from = null;
  /** 一样东西变成另一样：浏览器会视图过渡就让它长过去，不会的直接换 */
  function morph(a, b, act) {
    if (!document.startViewTransition || calm.matches) return act();
    a.style.viewTransitionName = 'film';
    document.startViewTransition(() => { a.style.viewTransitionName = ''; act(); b.style.viewTransitionName = 'film'; }).finished.finally(() => { b.style.viewTransitionName = ''; });
  }
  if (theater.showModal) {
    for (const a of $$('[data-film]')) a.addEventListener('click', e => {
      if (e.metaKey || e.ctrlKey || e.shiftKey) return;
      e.preventDefault();
      const at = `/film/${FILMS[a.dataset.film]}/`;
      if (film.dataset.at !== at) {
        film.dataset.at = at;
        film.poster = at + 'poster.webp';
        film.replaceChildren(...[['master.m3u8', 'application/vnd.apple.mpegurl'], ['film.mp4', 'video/mp4']].map(([f, type]) => Object.assign(document.createElement('source'), { src: at + f, type })));
        film.load();
      }
      for (const c of clips.values()) if (!c.v.paused) { c.v.pause(); c.back = true; }
      from = $('img', a) ?? a;
      morph(from, film, () => { theater.showModal(); root.style.overflow = 'hidden'; });
      film.play().catch(() => {});
    });
    const shut = () => { if (theater.open) morph(film, from, () => theater.close()); };
    $('.shut', theater).addEventListener('click', shut);
    theater.addEventListener('cancel', e => { e.preventDefault(); shut(); });
    theater.addEventListener('close', () => {
      film.pause();
      document.documentElement.style.overflow = '';
      for (const c of clips.values()) if (c.back) { c.back = false; c.go(); }
    });
  }
})();
