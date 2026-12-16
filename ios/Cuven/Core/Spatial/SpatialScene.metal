#include <metal_stdlib>
using namespace metal;

// 视差观影的空间场景（Core/Spatial/SpatialRenderer.swift 用；函数名都带 ss_ 前缀）。照 Apple 空间场景的做法：
// 单张画面估出深度 → 前景（原画面）、背景（把前景挖掉、用四周的背景补上）两层 → 按头的位置各自按深度错开。
//
// 第 2 版（用户截图：尾翼一级一级的锯齿、发动机一带糊成一块，要求「使用算法抵抗锯齿和减少画面损失」）：
// 以前前景是一张 518 × 392 格的网格，跨断层的三角形整格丢掉——轮廓只能沿格子走（屏上一格 4–5 像素，就是台阶），
// 丢掉的那一格连前景自己的边也一起丢了，露出糊的背景。现在改成逐像素：
//   · 每个屏幕像素沿视差的方向往回找（像视差遮挡映射 / relief mapping）：从近到远一步步试「如果这里的东西在深度 t，
//     它原来在画面的哪里」，第一个对得上的就是看得见的那个面（近的自然挡住远的），再二分细化到一步的 1/32；
//   · 落在「断层的墙」上（这一刻被拉开、本来被前景挡着看不见的地方）才换成补出来的背景，按拉开了几个像素平滑地混
//     （0.6 → 2 像素），轮廓是逐像素、带过渡的，没有台阶；头在正中时一步就找到，画面和原片一模一样；
//   · 深度先按画面亮度「联合双边上采样」到 2 倍（Kopf 2007）：深度的边贴着画面里真正的轮廓走，细的尾翼、天线不再糊成一团；
//   · 每格先算好「附近最近的深度」（最大值滤波，半径盖住最大的视差），每个像素从那里开始找，背景那一大片一两步就到；
//   · 补背景的推拉也在 2 倍分辨率上做，露出来的那一条更清楚；
//   · 片源比屏幕大（4K 放到手机上）时在一个屏幕像素的范围里取 4 个点平均，细节不闪。
//
// 全沉浸（用户要求「现在3D感不够 我要全沉浸3D 让用户感觉在真实场景中」）：
//   · 视差量比第 1 版大约 5 倍（「沉浸」档：头挪到头时最近、最远两层错开画面框宽的 22%），屏幕平面放在偏远处（0.35）：
//     背景大致稳在屏幕里，近处的东西反着走、浮在屏幕外面；凑近时近的变大、远的变小（透视）；
//   · 画面框外面（上下 / 左右的黑边）用画面边上延伸出来的柔光铺满，跟着最远那一层一起动，整块屏幕都是场景；
//     头挪得太远、露出片源外面的地方，也用这层柔光接上，不出黑块、不拉丝；
//   · 每个像素先看「附近最近和最远的深度」（1/4 分辨率上的最大 / 最小值滤波，半径盖住最大的视差），只在这一段里找，
//     视差大了也不漏细的东西。
//
// 每一张做了深度的片源帧（计算着色器；低分辨率 = 模型的 518 × 392，高分辨率 = 它的 2 倍）：
//   ss_depth_norm  模型出来的相对逆深度按这一帧的 2%–98% 分位拉到 0（远）…1（近），和上一张按差异加权混一点（压闪烁；切镜头不混）
//   ss_min_h/v + ss_box_h/v  背景深度：周围最远的（逆深度的最小值），再抹平，且不比原深度近
//   ss_range_*     附近最近、最远的深度（1/4 分辨率，步进的起点和终点）
//   ss_glow_build  画面缩成一小张（64 宽），给画面框外面的柔光用
//   ss_upsample    深度按亮度联合双边上采样到高分辨率
//   ss_bg_seed     高分辨率的 RGB + 「这里是不是背景」（原深度和背景深度差不多才算）
//   ss_pull/push   推拉补洞（Gortler 1996）：只用背景像素一层层缩小再放大，填进前景挖掉的地方
// 每次刷新：ss_quad + ss_scene，一个铺满整个屏幕的三角形，逐像素算（画面框里是场景，框外是柔光）。

constexpr sampler ssLinear(coord::normalized, address::clamp_to_edge, filter::linear);

struct SSPrep {
    float4 norm;    // x 低分位, y 1/(高分位−低分位), z 和上一张混多少（0：切镜头/第一张）, w 差多少以上不混
    float4 bg;      // x、y 「原深度比背景深度近多少」从 x 到 y 算前景（不当背景用）
    float4 range;   // Y/CbCr 的范围换算（和 MFDraw.range 同一套）
    float4 toR;
    float4 toG;
    float4 toB;
};

struct SSDraw {
    float4 head;    // x、y 头的偏移（x 向右、y 向下，−1…1），z 凑近多少（1 − 远近），w 深度用多少（0：整张在最远处 … 1）
    float4 shape;   // x 视差量 A（占画面框）, y 屏幕所在的深度 ws, z 凑近时按深度缩放的系数, w 整体放大（给挪动留余量）
    float4 march;   // x 整段（深度 1 → 0）走几步, y 二分几次, z、w 墙拉开多少像素开始换背景、到多少全换
    float4 view;    // x、y 画面框宽高（像素）, z 暗边宽（像素）, w 1：显示深度图
    float4 rect;    // x、y 画面框左上角（像素）, z、w 宽高（像素）
    float4 range;
    float4 toR;
    float4 toG;
    float4 toB;
    float4 flags;   // x 暗边多深, y 1：片源比屏幕大（4 点取样）, z 上下方向的视差系数, w 没用
    float4 extra;   // x、y 一个屏幕像素在片源里的 1/4（4 点取样的偏移）, z 框外柔光多亮, w 柔光往外淡得多快
};

struct SSVertexOut {
    float4 position [[position]];
    float2 uv;
};

static float3 ss_rgb(float3 ycc, float4 range, float4 toR, float4 toG, float4 toB) {
    float y = (ycc.x - range.y) * range.x;
    float2 c = (ycc.yz - range.w) * range.z;
    float3 yuv = float3(y, c);
    return saturate(float3(dot(toR.xyz, yuv), dot(toG.xyz, yuv), dot(toB.xyz, yuv)));
}

/// 亮度的锐利取样（Catmull-Rom，5 次双线性；1080p 放大到屏幕上不发软。和 MotionFlow.metal 的 mf_y_sharp 同一个）
static float ss_y_sharp(texture2d<float, access::sample> Y, float2 uv) {
    float2 size = float2(Y.get_width(), Y.get_height());
    float2 pos = uv * size;
    float2 p1 = floor(pos - 0.5) + 0.5;
    float2 f = pos - p1;
    float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
    float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
    float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
    float2 w3 = f * f * (-0.5 + 0.5 * f);
    float2 w12 = w1 + w2;
    float2 t0 = (p1 - 1.0) / size;
    float2 t3 = (p1 + 2.0) / size;
    float2 t12 = (p1 + w2 / w12) / size;
    float wc = w12.x * w12.y;
    float wl = w0.x * w12.y;
    float wr = w3.x * w12.y;
    float wu = w12.x * w0.y;
    float wd = w12.x * w3.y;
    float v = Y.sample(ssLinear, float2(t12.x, t12.y), level(0)).r * wc
            + Y.sample(ssLinear, float2(t0.x, t12.y), level(0)).r * wl
            + Y.sample(ssLinear, float2(t3.x, t12.y), level(0)).r * wr
            + Y.sample(ssLinear, float2(t12.x, t0.y), level(0)).r * wu
            + Y.sample(ssLinear, float2(t12.x, t3.y), level(0)).r * wd;
    return saturate(v / (wc + wl + wr + wu + wd));
}

// MARK: - 深度（每张做了深度的帧一次）

kernel void ss_depth_norm(texture2d<float, access::read> raw [[texture(0)]],
                          texture2d<float, access::read> prev [[texture(1)]],
                          texture2d<float, access::write> out [[texture(2)]],
                          constant SSPrep &P [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    float n = saturate((raw.read(gid).r - P.norm.x) * P.norm.y);
    if (P.norm.z > 0.0) {
        uint2 q = min(gid, uint2(prev.get_width() - 1, prev.get_height() - 1));
        float p = prev.read(q).r;
        // 差得少（闪烁）才混；差得多（东西在动）直接用新的，不拖影
        float keep = P.norm.z * (1.0 - smoothstep(P.norm.w, P.norm.w * 3.0, fabs(n - p)));
        n = mix(n, p, keep);
    }
    out.write(float4(n, 0.0, 0.0, 1.0), gid);
}

kernel void ss_min_h(texture2d<float, access::read> src [[texture(0)]],
                     texture2d<float, access::write> dst [[texture(1)]],
                     constant int &radius [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    int w = int(src.get_width());
    int h = int(src.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float m = 1.0;
    for (int d = -radius; d <= radius; d++) {
        int x = clamp(int(gid.x) + d, 0, w - 1);
        m = min(m, src.read(uint2(x, gid.y)).r);
    }
    dst.write(float4(m, 0.0, 0.0, 1.0), gid);
}

kernel void ss_min_v(texture2d<float, access::read> src [[texture(0)]],
                     texture2d<float, access::write> dst [[texture(1)]],
                     constant int &radius [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    int w = int(src.get_width());
    int h = int(src.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float m = 1.0;
    for (int d = -radius; d <= radius; d++) {
        int y = clamp(int(gid.y) + d, 0, h - 1);
        m = min(m, src.read(uint2(gid.x, y)).r);
    }
    dst.write(float4(m, 0.0, 0.0, 1.0), gid);
}

/// 4 × 4 一块里最近、最远的深度（r 最近 = 最大，g 最远 = 最小）
kernel void ss_range_down(texture2d<float, access::read> src [[texture(0)]],
                          texture2d<float, access::write> dst [[texture(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    uint2 last = uint2(src.get_width() - 1, src.get_height() - 1);
    float mx = 0.0;
    float mn = 1.0;
    for (uint j = 0; j < 4; j++) {
        for (uint i = 0; i < 4; i++) {
            float d = src.read(min(gid * 4 + uint2(i, j), last)).r;
            mx = max(mx, d);
            mn = min(mn, d);
        }
    }
    dst.write(float4(mx, mn, 0.0, 1.0), gid);
}

kernel void ss_range_h(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       constant int &radius [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    int w = int(src.get_width());
    int h = int(src.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float mx = 0.0;
    float mn = 1.0;
    for (int d = -radius; d <= radius; d++) {
        float2 v = src.read(uint2(clamp(int(gid.x) + d, 0, w - 1), gid.y)).rg;
        mx = max(mx, v.r);
        mn = min(mn, v.g);
    }
    dst.write(float4(mx, mn, 0.0, 1.0), gid);
}

kernel void ss_range_v(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       constant int &radius [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    int w = int(src.get_width());
    int h = int(src.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float mx = 0.0;
    float mn = 1.0;
    for (int d = -radius; d <= radius; d++) {
        float2 v = src.read(uint2(gid.x, clamp(int(gid.y) + d, 0, h - 1))).rg;
        mx = max(mx, v.r);
        mn = min(mn, v.g);
    }
    dst.write(float4(mx, mn, 0.0, 1.0), gid);
}

/// 画面缩成一小张（每格 4 × 4 个取样点平均），画面框外面的柔光用
kernel void ss_glow_build(texture2d<float, access::sample> Y [[texture(0)]],
                          texture2d<float, access::sample> C [[texture(1)]],
                          texture2d<float, access::write> out [[texture(2)]],
                          constant SSPrep &P [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
    uint W = out.get_width();
    uint H = out.get_height();
    if (gid.x >= W || gid.y >= H) return;
    float2 cell = 1.0 / float2(W, H);
    float3 acc = float3(0.0);
    for (int j = 0; j < 4; j++) {
        for (int i = 0; i < 4; i++) {
            float2 uv = (float2(gid) + (float2(float(i), float(j)) + 0.5) * 0.25) * cell;
            acc += ss_rgb(float3(Y.sample(ssLinear, uv, level(0)).r, C.sample(ssLinear, uv, level(0)).rg), P.range, P.toR, P.toG, P.toB);
        }
    }
    out.write(float4(acc / 16.0, 1.0), gid);
}

kernel void ss_box_h(texture2d<float, access::read> src [[texture(0)]],
                     texture2d<float, access::write> dst [[texture(1)]],
                     constant int &radius [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    int w = int(src.get_width());
    int h = int(src.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float s = 0.0;
    for (int d = -radius; d <= radius; d++) {
        int x = clamp(int(gid.x) + d, 0, w - 1);
        s += src.read(uint2(x, gid.y)).r;
    }
    dst.write(float4(s / float(2 * radius + 1), 0.0, 0.0, 1.0), gid);
}

/// 竖着抹平，再和原深度取远的那个（背景层不能比原画面近）
kernel void ss_box_v(texture2d<float, access::read> src [[texture(0)]],
                     texture2d<float, access::read> depth [[texture(1)]],
                     texture2d<float, access::write> dst [[texture(2)]],
                     constant int &radius [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    int w = int(src.get_width());
    int h = int(src.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float s = 0.0;
    for (int d = -radius; d <= radius; d++) {
        int y = clamp(int(gid.y) + d, 0, h - 1);
        s += src.read(uint2(gid.x, y)).r;
    }
    float b = min(s / float(2 * radius + 1), depth.read(gid).r);
    dst.write(float4(b, 0.0, 0.0, 1.0), gid);
}

/// 联合双边上采样（Kopf 2007）：高分辨率的每一格看周围 4 × 4 个低分辨率深度，离得近、亮度和这一格像的权重大。
/// 深度的边就贴着画面里亮度变化的地方走（尾翼、天线的边），而不是低分辨率格子糊出来的那条
kernel void ss_upsample(texture2d<float, access::read> low [[texture(0)]],
                        texture2d<float, access::sample> Y [[texture(1)]],
                        texture2d<float, access::write> out [[texture(2)]],
                        uint2 gid [[thread_position_in_grid]]) {
    uint W = out.get_width();
    uint H = out.get_height();
    if (gid.x >= W || gid.y >= H) return;
    int lw = int(low.get_width());
    int lh = int(low.get_height());
    float2 lsize = float2(lw, lh);
    float2 uv = (float2(gid) + 0.5) / float2(W, H);
    float g = Y.sample(ssLinear, uv, level(0)).r;
    float2 lp = uv * lsize - 0.5;
    float2 base = floor(lp);
    float wsum = 0.0;
    float dsum = 0.0;
    for (int j = -1; j <= 2; j++) {
        for (int i = -1; i <= 2; i++) {
            float2 c = base + float2(float(i), float(j));
            int2 ci = clamp(int2(c), int2(0), int2(lw - 1, lh - 1));
            float d = low.read(uint2(ci)).r;
            float gl = Y.sample(ssLinear, (float2(ci) + 0.5) / lsize, level(0)).r;
            float2 dxy = lp - c;
            float ws = exp(-dot(dxy, dxy) * 0.78);
            float dg = g - gl;
            float wr = max(exp(-dg * dg * 200.0), 1e-3);
            wsum += ws * wr;
            dsum += ws * wr * d;
        }
    }
    out.write(float4(dsum / max(wsum, 1e-6), 0.0, 0.0, 1.0), gid);
}

/// 背景层的种子：这一格的颜色（4 次双线性取样平均）+ 它算不算背景（a：1 是背景，0 是要补的前景）
kernel void ss_bg_seed(texture2d<float, access::sample> Y [[texture(0)]],
                       texture2d<float, access::sample> C [[texture(1)]],
                       texture2d<float, access::sample> depth [[texture(2)]],
                       texture2d<float, access::sample> back [[texture(3)]],
                       texture2d<float, access::write> out [[texture(4)]],
                       constant SSPrep &P [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    uint W = out.get_width();
    uint H = out.get_height();
    if (gid.x >= W || gid.y >= H) return;
    float2 px = 1.0 / float2(W, H);
    float2 uv = (float2(gid) + 0.5) * px;
    float3 ycc = float3(0.0);
    for (int i = 0; i < 4; i++) {
        float2 o = (float2(float(i & 1), float(i >> 1)) - 0.5) * 0.5 * px;
        ycc += float3(Y.sample(ssLinear, uv + o, level(0)).r, C.sample(ssLinear, uv + o, level(0)).rg);
    }
    float3 rgb = ss_rgb(ycc * 0.25, P.range, P.toR, P.toG, P.toB);
    float d = depth.sample(ssLinear, uv, level(0)).r - back.sample(ssLinear, uv, level(0)).r;
    float valid = 1.0 - smoothstep(P.bg.x, P.bg.y, d);
    out.write(float4(rgb, valid), gid);
}

/// 推拉补洞：往粗一层收（只数背景像素；颜色按权重平均，权重最多 1）
kernel void ss_pull(texture2d<float, access::read> fine [[texture(0)]],
                    texture2d<float, access::write> coarse [[texture(1)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= coarse.get_width() || gid.y >= coarse.get_height()) return;
    uint fw = fine.get_width();
    uint fh = fine.get_height();
    float3 c = float3(0.0);
    float W = 0.0;
    for (uint j = 0; j < 2; j++) {
        for (uint i = 0; i < 2; i++) {
            uint2 p = gid * 2 + uint2(i, j);
            if (p.x < fw && p.y < fh) {
                float4 v = fine.read(p);
                c += v.rgb * v.a;
                W += v.a;
            }
        }
    }
    coarse.write(W > 1e-4 ? float4(c / W, min(1.0, W)) : float4(0.0), gid);
}

/// 推拉补洞：往细一层放（这一层缺多少，就从补好的粗一层拿多少）
kernel void ss_push(texture2d<float, access::sample> coarse [[texture(0)]],
                    texture2d<float, access::read> fine [[texture(1)]],
                    texture2d<float, access::write> out [[texture(2)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    float4 v = fine.read(gid);
    float2 uv = (float2(gid) + 0.5) * 0.5 / float2(coarse.get_width(), coarse.get_height());
    float3 up = coarse.sample(ssLinear, uv, level(0)).rgb;
    out.write(float4(mix(up, v.rgb, saturate(v.a)), 1.0), gid);
}

// MARK: - 渲染（每次刷新，逐像素）

/// 一个铺满整个屏幕的三角形（位置按像素换成画面框里的 uv，在片元里算）
vertex SSVertexOut ss_quad(uint vid [[vertex_id]]) {
    SSVertexOut o;
    float2 p = float2(float((vid << 1) & 2), float(vid & 2));
    o.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv = float2(p.x, 1.0 - p.y);
    return o;
}

/// 深度为 w 的东西要出现在画面框里的 q 处，它原来在片源的哪里（正向是：整体放大、凑近时按深度缩放、再按头的位置错开——
/// 比屏幕远的跟着头走，比屏幕近的反着走）
static float2 ss_source(float2 q, float w, constant SSDraw &D) {
    float2 h = D.head.xy * float2(1.0, D.flags.z);
    float s = D.shape.w * (1.0 + D.shape.z * D.head.z * (w - D.shape.y));
    return 0.5 + (q - 0.5 - h * (D.shape.x * (D.shape.y - w))) / s;
}

static float3 ss_video(texture2d<float, access::sample> Y, texture2d<float, access::sample> C, float2 u, constant SSDraw &D) {
    float3 ycc;
    if (D.flags.y > 0.5) {
        // 片源比屏幕大：一个屏幕像素的范围里取 4 个点平均（不然细节会闪、会有锯齿）
        float2 o = D.extra.xy;
        float2 a = u + float2(-o.x, -o.y);
        float2 b = u + float2(o.x, -o.y);
        float2 c = u + float2(-o.x, o.y);
        float2 d = u + float2(o.x, o.y);
        float y = Y.sample(ssLinear, a, level(0)).r + Y.sample(ssLinear, b, level(0)).r
                + Y.sample(ssLinear, c, level(0)).r + Y.sample(ssLinear, d, level(0)).r;
        float2 ch = C.sample(ssLinear, a, level(0)).rg + C.sample(ssLinear, b, level(0)).rg
                  + C.sample(ssLinear, c, level(0)).rg + C.sample(ssLinear, d, level(0)).rg;
        ycc = float3(y * 0.25, ch * 0.25);
    } else {
        ycc = float3(ss_y_sharp(Y, u), C.sample(ssLinear, u, level(0)).rg);
    }
    return ss_rgb(ycc, D.range, D.toR, D.toG, D.toB);
}

/// 柔光：小图上 5 点平滑取样（再放大到整块黑边也不见格子）
static float3 ss_glow(texture2d<float, access::sample> G, float2 uv) {
    float2 t = 1.0 / float2(G.get_width(), G.get_height());
    float3 c = G.sample(ssLinear, uv, level(0)).rgb * 0.4;
    c += G.sample(ssLinear, uv + float2(t.x, 0.0), level(0)).rgb * 0.15;
    c += G.sample(ssLinear, uv - float2(t.x, 0.0), level(0)).rgb * 0.15;
    c += G.sample(ssLinear, uv + float2(0.0, t.y), level(0)).rgb * 0.15;
    c += G.sample(ssLinear, uv - float2(0.0, t.y), level(0)).rgb * 0.15;
    return c;
}

/// 画面框边上一圈很淡的暗边（往里平滑地淡掉）
static float ss_frame(float2 px, constant SSDraw &D) {
    float2 a = px - D.rect.xy;
    float2 b = D.rect.xy + D.rect.zw - px;
    float e = min(min(a.x, a.y), min(b.x, b.y));
    float t = smoothstep(0.0, 1.0, saturate(e / max(1.0, D.view.z)));
    return 1.0 - D.flags.x * (1.0 - t);
}

fragment float4 ss_scene(SSVertexOut in [[stage_in]],
                         constant SSDraw &D [[buffer(0)]],
                         texture2d<float, access::sample> Y [[texture(0)]],
                         texture2d<float, access::sample> C [[texture(1)]],
                         texture2d<float, access::sample> depth [[texture(2)]],
                         texture2d<float, access::sample> back [[texture(3)]],
                         texture2d<float, access::sample> color [[texture(4)]],
                         texture2d<float, access::sample> range [[texture(5)]],
                         texture2d<float, access::sample> glow [[texture(6)]]) {
    float2 q = (in.position.xy - D.rect.xy) / D.rect.zw;
    float k = D.head.w;
    float2 outside = max(max(-q, q - 1.0), float2(0.0));

    // 画面框外面（黑边）：最远那一层延伸出来的柔光，离框越远越暗
    if (outside.x > 0.0 || outside.y > 0.0) {
        float2 ug = clamp(ss_source(q, 0.0, D), 0.0, 1.0);
        float away = length(outside * D.rect.zw) / max(D.rect.z, D.rect.w);
        float3 g = D.view.w > 0.5 ? float3(0.0) : ss_glow(glow, ug);
        return float4(g * D.extra.z * exp(-away * D.extra.w), 1.0);
    }

    float shade = ss_frame(in.position.xy, D);
    float2 u;
    float wHit = 0.0;
    float wall = 0.0;
    if (k < 0.001) {
        // 深度还没好：整张当最远的一层（= 窗户效果）
        u = ss_source(q, 0.0, D);
    } else {
        // 1. 只在「附近最近 … 最远」这一段深度里，由近到远一步步找第一个对得上的面
        float2 mm = range.sample(ssLinear, ss_source(q, D.shape.y, D), level(0)).rg * k;
        float top = min(1.0, mm.r + 0.03);
        float bottom = max(0.0, mm.g - 0.03);
        int steps = clamp(int(ceil(D.march.x * (top - bottom))), 2, 64);
        float hi = top;
        float lo = top;
        float f0 = depth.sample(ssLinear, ss_source(q, top, D), level(0)).r * k - top;
        if (f0 < 0.0) {
            lo = bottom;
            for (int i = 1; i <= steps; i++) {
                float t = top - (top - bottom) * float(i) / float(steps);
                float f = depth.sample(ssLinear, ss_source(q, t, D), level(0)).r * k - t;
                if (f >= 0.0) {
                    lo = t;
                    break;
                }
                hi = t;
            }
            // 2. 二分细化（hi 那头还没碰到面，lo 那头已经碰到）
            int refine = int(D.march.y);
            for (int j = 0; j < refine; j++) {
                float m = 0.5 * (hi + lo);
                float f = depth.sample(ssLinear, ss_source(q, m, D), level(0)).r * k - m;
                if (f >= 0.0) { lo = m; } else { hi = m; }
            }
        }
        u = ss_source(q, lo, D);
        wHit = depth.sample(ssLinear, u, level(0)).r * k;

        // 3. 落在断层的墙上吗：沿视差方向前后各一格高分辨率深度，差多少、这一刻两边被拉开几个像素
        float2 h = D.head.xy * float2(1.0, D.flags.z);
        float hl = length(h);
        float2 dir = hl > 1e-5 ? h / hl : float2(1.0, 0.0);
        float2 dd = dir / float2(depth.get_width(), depth.get_height());
        float jump = fabs(depth.sample(ssLinear, u + dd, level(0)).r - depth.sample(ssLinear, u - dd, level(0)).r) * k;
        float apart = jump * hl * D.shape.x * length(dir * D.view.xy)
                    + jump * fabs(D.shape.z * D.head.z) * D.shape.w * length((u - 0.5) * D.view.xy);
        wall = smoothstep(D.march.z, D.march.w, apart) * smoothstep(0.02, 0.06, jump);
    }

    float3 rgb;
    if (D.view.w > 0.5) {
        rgb = mix(float3(wHit), float3(wHit) * float3(0.55, 0.75, 1.0), wall);
    } else {
        rgb = ss_video(Y, C, u, D);
        if (wall > 0.001) {
            // 4. 墙上（本来被前景挡着、这一刻露出来的地方）：背景层自己也按它的深度错开，几次不动点迭代就收敛（背景深度很平滑）
            float2 ub = u;
            for (int i = 0; i < 3; i++) {
                ub = ss_source(q, back.sample(ssLinear, ub, level(0)).r * k, D);
            }
            rgb = mix(rgb, color.sample(ssLinear, ub, level(0)).rgb, wall);
        }
        // 5. 露出片源外面（头挪得太远）：用柔光接上，不拉丝
        float2 beyond = max(max(-u, u - 1.0), float2(0.0));
        float reveal = smoothstep(0.0, 0.012, max(beyond.x, beyond.y));
        if (reveal > 0.0) {
            rgb = mix(rgb, ss_glow(glow, clamp(u, 0.0, 1.0)) * D.extra.z, reveal);
        }
    }
    return float4(rgb * shade, 1.0);
}
