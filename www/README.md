# Cuven Max 介绍页（www.cuven.us）

用户要求（2026-12-24）：「www.Cuven.us 也上线」「参考 apple.com/apple-vision-pro 的 UI/UX 动效和布局，尽量相近来吸引用户使用和下载」「让搜索引擎可以搜到 Cuven Max」「学习 Apple 官网的宣传词和口吻」「中文一般要调小一点，应该和英文呈现的效果一致」。

- Worker `cuven-www`。页面、脚本打包在 Worker 里；片子和图片在 R2 桶 `cuven-www`（绑定 `MEDIA`）。**素材不进这个公开仓库**，它们从做广告的私有仓库剪出来。
- `cuven.us` 只管跳到 `www.cuven.us`（301）。以前在这个域名上的网页播放器是 Worker `steam`，一直留着没动，`deploy.py back` 一条命令换回去。

| 文件 | 是什么 |
| --- | --- |
| `site/index.html` | 页面的字和结构。视频写 `<video class="clip" data-clip="名字">`，对应桶里的 `clip/名字.mp4` 和封面 `clip/名字.webp` |
| `site/site.css` | 样式，三档：≤734（手机、iPhone Duo 折起和展开竖拿）、735–1068（iPad、Duo 展开横拿）、≥1069 |
| `site/site.js` | 动效：开场图随滚动虚掉、大标题从钉住的视频上滚过去、视频看得见才放、横滑卡片、看完整影片 |
| `site/hero.html` | 开场：手机掀开的两秒动画（只放一次）和放完换上的大图。动画最后一帧要和大图是同一张 |
| `site/reel.js`、`site/reel.wgsl` | 技术那章的实时 3D：时间线和交互、着色器。`site/reel.gl.json` 是翻出来的 GLSL，别手改 |
| `tools/glsl.mjs` | 把 `reel.wgsl` 翻成 GLSL（要 `cargo install naga-cli`）。改了 WGSL 不翻，`build.mjs` 不让传 |
| `tools/scene.py` | 画实时 3D 用的那张夜景和它的深度图（原创） |
| `tools/cards.py` | 画几张卡片用的：舷窗外的云海、粒子拼的锁和云（原创） |
| `tools/moon.py` | 同一幅夜景画成会动的一段：《月亮比昨晚近》，两个镜头，能循环（原创） |
| `tools/clips.py` | 把拍好的原片压成网页用的：H.264、HEVC、封面；横着、竖着各拍了一版的一起压 |
| `tools/mark.py` | 看不见的版权字样：页面底纹、图片、视频都打上，截了屏、压过一遍也还在；`show` 把它显出来 |
| `tools/pair.py` | 前后对比的两条片子叠成一条（上半幅原片、下半幅增强后），网页上拖着那条线看的就是它 |
| `tools/gaps.cjs` | 尺子：九种屏幕上，从头到尾每两样东西之间空多少 |
| `worker.js` | 路由、R2 的分段读取（Range，iPhone 放视频一定要）和边缘缓存、robots、不得用来训练模型的机器可读声明（`tdm-reservation`、`tdmrep.json`）、404 |
| `build.mjs` | 拼好要传的几个文件：样式进页面、结构化信息（应用、宣传片）、影片页 `/films/<名字>`、站点地图 |
| `serve.mjs`、`test.mjs` | 本机看样子、测试 |
| `deploy.py` | 上线 |

## 几条规矩

- **横竖两版**：片子竖着另拍了一版的，`<video>` 上加 `data-tall`，窗口是竖的（宽高比不到 9:10）就放 `名字-t` 那一份，转屏、开合 iPhone Duo 时跟着换。
- **字号**：中文字面撑满整格，同样的字号看着比英文大一圈。标题约按英文的八成、正文约按八五折，字重也轻一档。
- **间距和留白**（用户 2026-12-25：「间距和留白全部都要控制好」「参考 Apple 的所有页面，拉取源代码看」）：只用 `site.css` 开头那几档，别处不另写数。
  几档的数是照 apple.com.cn 的 Vision Pro、iPhone Duo 两页在三种宽度上量出来的（字按墨迹算）：章与章 184 / 134 / 112，正文到卡片 116 / 80 / 56，大画面到正文 84 / 64 / 50，标题到导语 50 / 44 / 36，画面到说明 34 / 32 / 28，小标题到大标题 24 / 21 / 20。
  行高也照它的中文页：正文 1.45–1.5 倍，大标题 1.12 倍左右。
- **字的上下贴着墨迹算**：行高里多出来的用负的外边距收掉（`site.css` 里 `--up` 那条），写空多少就真的空多少。新加的字要进那条选择器，装它的要是竖排的 flex。改完跑一遍 `tools/gaps.cjs`。
- **居中**：行尾的全角标点挂到外面、不算宽度（`build.mjs` 自动包上 `.hang`），不然整行看着往左偏半个字。
- **文案**：短句、对仗、先说感受再说本事。每一句都要是 App 真的做得到的，数字要有脚注写出处；全角标点；不写「片源」，不写影片数量，不写清晰度。
- **不提网页版**（用户要求）：没有链接，没有字样。
- 只写播放器本身的本事，不拿「有什么片子看」当卖点。
- 动效只用在说得清楚的地方：滚动推进、进来一次；`prefers-reduced-motion` 时全停，视频换成封面。省流量模式不自动放（iPhone 的浏览器不告诉网页有没有开低数据模式，认不出来）。
- 滚动动画认得滚动时间线的浏览器写在 CSS 里，不认得的由 `site.js` 算，两份的数要一样。
- 脚注在正文里写 `<!--n:名字-->`，编号和次序由 `build.mjs` 排。
- **看不见的版权字样**（用户 2026-12-25：「给所有图片和内容打上隐藏标记」「只有 AI 看得到的水印」）：新的底色写成 `background:var(--l),颜色`（白底）或 `var(--d)`（黑底）；新的图先过 `tools/mark.py img`；
  片子由 `clips.py` 打。苹果、Topaz 的画面不打（`--plain`），那不是我们的。手机小字、电脑大字，深浅是拿没看过的 AI 盲读、再按人眼分辨力算出来的，别随手调。
- 片子、图片存一年（`immutable`），所以**换内容一定要换名字**：影片换文件夹名（`build.mjs` 的 `FILMS` 和 `site.js` 的 `FILMS`），开场图换编号。

## 实时 3D

用户要求（2026-12-24）：「要酷」「网页要有技术含量，全部使用前沿技术，对得起 Cuven Max 前沿技术」。

- 滚动一共走四步：眼睛（跟着鼠标、手指转）→ 扎进瞳孔 → 光点拼成一幅画面，再退到各自的远近，绕着看一圈 → 合成一扇窗，画面在玻璃后面，盯着谁谁清楚。每一步的样子都在 `reel.js` 的 `plan()` 里由滚动位置算出来，倒着滚也成立。
- WebGPU 优先，没有的用 WebGL 2（iOS 26 以前），两边都没有、开着「减弱动态效果」或省流量的用 `.lens` 那扇 CSS 的窗。
- 准备的时候、放到一半显卡断开，图没取到，等了 15 秒还没好：都换回那扇窗，页面停在眼前的位置，不会被甩走。
- 着色器里别拿可能是负数的东西当 `pow` 的底数：苹果显卡上结果没有保证，平方、立方直接乘。
- 屏幕是 HDR、浏览器认 `toneMapping: extended` 时，画布用 `rgba16float`，亮部超过页面的白。
- 跟不上的设备先降画布大小，再降光点数；页面上写的光点数是实际在画的数。
- 调的时候可以在 `.reel` 上写 `data-at`（停在哪一步，0 到 1）、`data-scale`（画布比例）、`data-dots`（横着几个点）。
- 没有显卡的机器上 WebGPU 画不到画布，要看样子就把 `navigator.gpu` 去掉，走 WebGL 那条路。

## 片子的几份

每段 `clip/<名字>.mp4`（H.264）另有一份 `<名字>-h.mp4`（HEVC 十比特，小四成多），认得 HEVC 的浏览器拿这一份，放不出来自动换回去。写了 `data-glow` 的（亮度那段）在 HDR 屏上放 `<名字>-x.mp4`（HDR10）。

## 影片

`film/<名字>/`：`master.m3u8`（1080 / 720 / 480 三档，fMP4，一档一个文件、按字节取）、`film.mp4`（放不了 HLS 的浏览器用）、`poster.webp`。发布页 share.cuven.us 的首页也用这几个地址。

## 测试、上线

```sh
# 在装了 wrangler 的文件夹里跑
node <仓库>/www/test.mjs <素材文件夹>
node <仓库>/www/serve.mjs <素材文件夹> 8790      # 本机看样子

python3 -I www/deploy.py media <素材文件夹>     # 只传变了的
python3 -I www/deploy.py put                  # 传页面；还没接上域名时给一个试看地址
python3 -I www/deploy.py live                 # 接上 www.cuven.us
python3 -I www/deploy.py search               # 防火墙给搜索引擎放行，通知 IndexNow
python3 -I www/deploy.py check
```

整个 cuven.us 有一条防火墙规则（后台「AI Crawl Control」建的）按名字挡爬虫，里面也有 Googlebot、bingbot、百度、Applebot。`search` 在它的条件里写上例外：这四家在 `www.cuven.us` 上放行；别的子域名照旧挡着，AI 爬虫在哪儿都照旧挡着。
以后在后台的 AI Crawl Control 里改设置，可能会把这条例外冲掉，再跑一次 `search` 就好。
