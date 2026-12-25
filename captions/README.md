# 字幕翻译（captions.cuven.us）

没有中文字幕的综艺，把别的语言的字幕翻成简体中文，给 App 用（`ios/Cuven/External/ExternalGloss.swift`）。用户要求 2026-12-24：「Gemma 4+DeepL 配合 设计一个算法融合翻译」「直接使用融合方案」「直接从英文或其他语言字幕直接→中文」「仅在综艺片并且没有中文字幕时生效」。

Worker `cuven-captions`，一个文件 `worker.js`，没有依赖。接口、额度、哪些东西会存下来，都写在文件开头。

## 怎么翻

一次一批，App 一批发 32 句连着的。

1. DeepL 把整场戏连着直译一遍，一两秒，先给 App 用着。
2. Gemma 4 先读懂：这场戏有谁、梗在哪、哪些叫法前后要一致。
3. Gemma 4 再对着原文和直译，写最后上屏的那一句。它看得到的有：角色设定、节目卡片（TMDB 的片名、类型、简介、常驻）、这个国家的综艺有什么习惯、这部节目定过的叫法、前一批的原文和定稿、几句示范。
4. 交出去之前用代码对一遍：漏了的、留着外文的、丢了数字的，用直译顶上。

记忆只有「叫法」和前一批。让模型自己写前情提要试过，写错的会一路错下去，反而更差。

## 额度

只用免费的，到头就停，不会去花钱：

| | 免费的 | 够翻多少 | 用完以后 |
| --- | --- | --- | --- |
| Workers AI（Gemma 4） | 每天 10,000 神经元，UTC 零点重来；用到 9,500 就停 | 一天大约两集半（一集 1,800 句） | 只给直译 |
| DeepL API Free | 钥匙一共给多少字算多少 | 一集大约 65,000 字 | 只靠 Gemma |

同一批字幕不管多少人看，只翻一次，180 天没人再要就删掉。存着的只有原文、译文和节目编号，不记是谁要的（App 的隐私说明里这样写着）。一个账户一天最多翻 3,000 句新的，也最多用掉全站一天免费额度的三分之一左右。

## 发布

```
CLOUDFLARE_API_TOKEN=… python3 captions/deploy.py --check     # 只看线上的状态
CLOUDFLARE_API_TOKEN=… DEEPL_API=… python3 captions/deploy.py
```

第一次会建好 Durable Object、绑上域名。`DEEPL_API` 有值时把它存成 Worker 的机密 `DEEPL_KEY`；没有就留着线上那一份。不打印。

## 测试

```
npm i miniflare                       # 装在哪儿都行，在那儿跑
node <仓库>/captions/test.mjs <仓库>/captions/worker.js
```

DeepL、Gemma、账户服务、TMDB 都换成假的。
