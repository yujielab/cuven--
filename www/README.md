# Cuven Max 介绍页（www.cuven.us）

用户要求（2026-12-24）：「www.Cuven.us 也上线」「参考 apple.com/apple-vision-pro 的 UI/UX 动效和布局，尽量相近来吸引用户使用和下载」「让搜索引擎可以搜到 Cuven Max」「学习 Apple 官网的宣传词和口吻」「中文一般要调小一点，应该和英文呈现的效果一致」。

- Worker `cuven-www`。页面、脚本打包在 Worker 里；片子和图片在 R2 桶 `cuven-www`（绑定 `MEDIA`）。**素材不进这个公开仓库**，它们从做广告的私有仓库剪出来。
- `cuven.us` 只管跳到 `www.cuven.us`（301）。以前在这个域名上的网页播放器是 Worker `steam`，一直留着没动，`deploy.py back` 一条命令换回去。

| 文件 | 是什么 |
| --- | --- |
| `site/index.html` | 页面的字和结构。视频写 `<video class="clip" data-clip="名字">`，对应桶里的 `clip/名字.mp4` 和封面 `clip/名字.webp` |
| `site/site.css` | 样式，三档：≤734（手机、iPhone Duo 折起和展开竖拿）、735–1068（iPad、Duo 展开横拿）、≥1069 |
| `site/site.js` | 动效：开场图随滚动虚掉、大标题从钉住的视频上滚过去、视频看得见才放、横滑卡片、看完整影片 |
| `site/hero.html` | 开场那张大图 |
| `worker.js` | 路由、R2 的分段读取（Range，iPhone 放视频一定要）和边缘缓存、robots、404 |
| `build.mjs` | 拼好要传的几个文件：样式进页面、结构化信息（应用、宣传片）、影片页 `/films/<名字>`、站点地图 |
| `serve.mjs`、`test.mjs` | 本机看样子、测试 |
| `deploy.py` | 上线 |

## 几条规矩

- **字号**：中文字面撑满整格，同样的字号看着比英文大一圈。标题约按英文的八成、正文约按八五折，字重也轻一档。
- **居中**：行尾的全角标点挂到外面、不算宽度（`build.mjs` 自动包上 `.hang`），不然整行看着往左偏半个字。
- **文案**：短句、对仗、先说感受再说本事。每一句都要是 App 真的做得到的，数字要有脚注写出处；全角标点；不写「片源」，不写影片数量，不写清晰度。
- **不提网页版**（用户要求）：没有链接，没有字样。
- 只写播放器本身的本事，不拿「有什么片子看」当卖点。
- 动效只用在说得清楚的地方：滚动推进、进来一次；`prefers-reduced-motion` 时全停，视频换成封面。省流量模式不自动放。
- 片子、图片存一年（`immutable`），所以**换内容一定要换名字**：影片换文件夹名（`build.mjs` 的 `FILMS` 和 `site.js` 的 `FILMS`），开场图换编号。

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
