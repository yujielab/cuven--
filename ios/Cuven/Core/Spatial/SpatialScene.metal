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
// 第 3 版（用户要求「画面损失减少至极限程度，自研算法最大程度抵消副作用…迭代到你认为已经完美的状态」）：
// 先在离线验证台（同一个模型、同一套算法的 numpy 复刻，真实照片）上一项项看、一项项改，再搬到这里：
//   · 背景层：以前「背景深度」只看周围 1/40 画面宽，视差一大，露出来的地方补进的是人自己的颜色（截图里人旁边的「重影」）。
//     现在前景 = 比周围（半径 = 最大视差能拉开的距离）最远的地方近得多的那些格子；背景深度也用推拉补出来（前景后面那一面的延续）；
//   · 补洞（露出来的地方）：先找「断层远的那一边」是哪一层（手臂后面是身体，不是远处的墙），从紧挨着洞的那条真实画面平移过来填
//     （洞宽按两边平滑的平台深度算，逐行不跳，没有条纹），试 3 个来源，深度对得上才用；都不行才用推拉补的颜色；
//   · 离得最近的东西位移柔和地收（tanh）：中景主体照样明显，最近的不会一挪就露出一大片；
//   · 不再整体放大裁掉一圈：头挪动时片源外面露出来的地方先照着边镜像延伸，再慢慢变成柔光；
//   · 轮廓：一个 2 × 2 像素块里深度差得多的地方（前景的边）再取 4 个子像素平均（自适应超采样），不再一级一级。
//
// 每一张做了深度的片源帧（计算着色器；低分辨率 = 模型的 518 × 392，高分辨率 = 它的 2 倍）：
//   ss_depth_norm  模型出来的相对逆深度按这一帧的 2%–98% 分位拉到 0（远）…1（近），和上一张按差异加权混一点（压闪烁；切镜头不混）
//   ss_fg_seed + 推拉 + ss_box_h/v  背景深度：前景那些格子当洞补上，再抹平，且不比原深度近
//   ss_plateau + ss_blur_rg_h/v  附近的前景平台（最近）和断层远侧（最远）深度，补洞时算洞宽、判定来源
//   ss_range_*     附近最近、最远的深度（1/4 分辨率，步进的起点和终点）
//   ss_glow_build  画面缩成一小张（64 宽），给画面框外面的柔光用
//   ss_upsample    深度按亮度联合双边上采样到高分辨率
//   ss_bg_seed     高分辨率的 RGB + 「这里是不是背景」（原深度和背景深度差不多才算）
//   ss_pull/push   推拉补洞（Gortler 1996）：只用背景像素一层层缩小再放大，填进前景挖掉的地方
// 每次刷新：ss_quad + ss_scene，一个铺满整个屏幕的三角形，逐像素算（画面框里是场景，框外是柔光）。

constexpr sampler ssLinear(coord::normalized, address::clamp_to_edge, filter::linear);

struct SSPrep {
    float4 norm;    // x 低分位, y 1/(高分位−低分位), z 和上一张混多少（0：切镜头/第一张）, w 差多少以上不混
    float4 bg;      // x、y 「原深度比背景深度近多少」从 x 到 y 算前景（不当背景用）, z 屏幕所在深度, w 近处收多少（tanh 的 k，0 不收）
    float4 range;   // Y/CbCr 的范围换算（和 MFDraw.range 同一套）
    float4 toR;
    float4 toG;
    float4 toB;
    float4 crop;    // 片源里真正的画面（去掉烧进去的黑边）：x、y、宽、高（0…1）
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
    float4 crop;    // 片源里真正的画面（去掉烧进去的黑边）：x、y、宽、高（0…1）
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

static float ss_norm1(float raw, constant SSPrep &P) {
    float n = saturate((raw - P.norm.x) * P.norm.y);
    // 比屏幕（主体）近的那一段柔和地收：ws + k·tanh((n − ws)/k)
    if (P.bg.w > 0.0 && n > P.bg.z) {
        n = P.bg.z + P.bg.w * tanh((n - P.bg.z) / P.bg.w);
    }
    return n;
}

kernel void ss_depth_norm(texture2d<float, access::read> raw [[texture(0)]],
                          texture2d<float, access::read> prev [[texture(1)]],
                          texture2d<float, access::write> out [[texture(2)]],
                          constant SSPrep &P [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
    int w = int(out.get_width());
    int h = int(out.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float n = ss_norm1(raw.read(gid).r, P);
    if (P.norm.z > 0.0) {
        // 时间上的稳定（像时间抗锯齿）：上一张先夹到这一张周围 3 × 3 的范围里再混——去闪烁，东西动了也不拖影
        float mn = n;
        float mx = n;
        for (int j = -1; j <= 1; j++) {
            for (int i = -1; i <= 1; i++) {
                float v = ss_norm1(raw.read(uint2(clamp(int(gid.x) + i, 0, w - 1), clamp(int(gid.y) + j, 0, h - 1))).r, P);
                mn = min(mn, v);
                mx = max(mx, v);
            }
        }
        uint2 q = min(gid, uint2(prev.get_width() - 1, prev.get_height() - 1));
        float p = clamp(prev.read(q).r, mn - P.norm.w * 0.5, mx + P.norm.w * 0.5);
        n = mix(n, p, P.norm.z);
    }
    out.write(float4(n, 0.0, 0.0, 1.0), gid);
}

// MARK: 人像抠图对齐深度的断层
//
// 深度模型的边是糊的，而且偏：验证台上（人按已知轮廓贴到 10 张不同背景上，跑同一份 Depth Anything V2 Small）
// 深度「一半」那条分界线离真实轮廓平均 1.9 格（深度图的格；手机上一格约 5 像素），其中往人里面吃进去 0.75 格——
// 人边上那一圈被当成背景留在后面，头一动就拉出丝、留下一道描边。同一帧的人像抠图（Vision，边比深度锐利得多）
// 告诉我们轮廓到底在哪：边带里两边各取「离轮廓 3 格以外」的可信深度求平均，按抠图重新分界。
// 验证台上分界线的误差 1.91 → 1.21 格，往里吃的 0.75 → 0.10 格；人前面更近的东西（抠图外、比人还近）不动。
// 抠图和深度都只覆盖真正的画面（同一个 crop、都是拉伸），深度格子的中心直接按 0…1 去取抠图。

/// 横着 7 格里抠图的最小、最大（判「离轮廓 3 格以外」用）
kernel void ss_snap_minmax_h(texture2d<float, access::sample> matte [[texture(0)]],
                             texture2d<float, access::write> dst [[texture(1)]],
                             uint2 gid [[thread_position_in_grid]]) {
    uint W = dst.get_width();
    uint H = dst.get_height();
    if (gid.x >= W || gid.y >= H) return;
    float y = (float(gid.y) + 0.5) / float(H);
    float mn = 1.0;
    float mx = 0.0;
    for (int d = -3; d <= 3; d++) {
        float x = (clamp(float(gid.x) + float(d), 0.0, float(W) - 1.0) + 0.5) / float(W);
        float v = matte.sample(ssLinear, float2(x, y), level(0)).r;
        mn = min(mn, v);
        mx = max(mx, v);
    }
    dst.write(float4(mn, mx, 0.0, 1.0), gid);
}

/// 竖着 7 格：合成 7 × 7 的最小、最大
kernel void ss_snap_minmax_v(texture2d<float, access::read> src [[texture(0)]],
                             texture2d<float, access::write> dst [[texture(1)]],
                             uint2 gid [[thread_position_in_grid]]) {
    int w = int(src.get_width());
    int h = int(src.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float mn = 1.0;
    float mx = 0.0;
    for (int d = -3; d <= 3; d++) {
        float2 v = src.read(uint2(gid.x, clamp(int(gid.y) + d, 0, h - 1))).rg;
        mn = min(mn, v.x);
        mx = max(mx, v.y);
    }
    dst.write(float4(mn, mx, 0.0, 1.0), gid);
}

/// 横着 17 格的平均：（可信的人, 可信的背景, 人那边的深度, 背景那边的深度）
kernel void ss_snap_box_h(texture2d<float, access::read> mm [[texture(0)]],
                          texture2d<float, access::read> depth [[texture(1)]],
                          texture2d<float, access::write> dst [[texture(2)]],
                          uint2 gid [[thread_position_in_grid]]) {
    int w = int(dst.get_width());
    int h = int(dst.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float4 s = float4(0.0);
    for (int d = -8; d <= 8; d++) {
        uint2 q = uint2(clamp(int(gid.x) + d, 0, w - 1), gid.y);
        float2 m = mm.read(q).rg;
        float D = depth.read(q).r;
        float F = m.x > 0.9 ? 1.0 : 0.0;
        float G = m.y < 0.1 ? 1.0 : 0.0;
        s += float4(F, G, D * F, D * G);
    }
    dst.write(s / 17.0, gid);
}

kernel void ss_snap_box_v(texture2d<float, access::read> src [[texture(0)]],
                          texture2d<float, access::write> dst [[texture(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
    int w = int(src.get_width());
    int h = int(src.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float4 s = float4(0.0);
    for (int d = -8; d <= 8; d++) {
        s += src.read(uint2(gid.x, clamp(int(gid.y) + d, 0, h - 1)));
    }
    dst.write(s / 17.0, gid);
}

/// 边带里按抠图重新分界：目标 = mix(背景那边的平均深度, 人那边的, smoothstep(0.35, 0.65, 抠图))
kernel void ss_snap_apply(texture2d<float, access::read> depth [[texture(0)]],
                          texture2d<float, access::read> sums [[texture(1)]],
                          texture2d<float, access::read> mm [[texture(2)]],
                          texture2d<float, access::sample> matte [[texture(3)]],
                          texture2d<float, access::write> dst [[texture(4)]],
                          texture2d<float, access::read> raw [[texture(5)]],
                          constant SSPrep &Q [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
    uint W = dst.get_width();
    uint H = dst.get_height();
    if (gid.x >= W || gid.y >= H) return;
    float D = depth.read(gid).r;
    float4 s = sums.read(gid);
    float2 m = mm.read(gid).rg;
    float P = matte.sample(ssLinear, (float2(gid) + 0.5) / float2(W, H), level(0)).r;
    float out = D;
    // 两边都有可信的格子、附近确实有轮廓、人比背景近
    if (s.x > 0.01 && s.y > 0.01 && m.x < 0.95 && m.y > 0.05) {
        float fg = s.z / s.x;
        float bg = s.w / s.y;
        bool infront = P < 0.5 && D > fg + 0.05;     // 抠图外、比人还近：人前面的东西，不动
        if (fg > bg + 0.02 && !infront) {
            float target = mix(bg, fg, smoothstep(0.35, 0.65, P));
            // 护栏（软门）：对齐是跟着抠图 1 : 1 走的，抠图偏了、滞后了就会把分界线带偏（压测，12 段合成视频的中位：
            // 偏大 2 格 → 2.1 格、偏大 4 格 → 4.4 格、滞后一帧 → 2.5 格，不对齐只有 1.4 格），还会在深度本来平的地方造台阶。
            // 所以看目标离「这一帧自己的深度」（归一化以后、还没和上一帧混的）3 × 3 范围有多远：超出的量占人和背景
            // 深度差的 30% 以内照常对齐，70% 以上不对齐（留着混过的深度），中间平滑过渡——分界线最多离深度自己的边一格多。
            // 验证台比过五种护栏（不做 / 硬夹 3 × 3 / 硬夹 5 × 5 / 软门参考混过的深度 / 这个）：
            //   抠图准：不做 0.23 格、这个 0.35 格（不对齐 1.36）；人边逐帧的抖：不做 0.75、这个 1.11（不对齐 1.25）；
            //   偏大 2 格 1.14、偏大 4 格 1.54、滞后一帧 1.34——都不比不对齐差。
            //   硬夹 3 × 3 一样抗偏，但会把这一帧的噪声带进来，抖到 2.63；参考混过的深度的软门抖得最少（0.91），
            //   偏大 2 格却还有 1.78（上一帧对偏了的结果会被当成「已有的深度」）
            float lo = 1.0;
            float hi = 0.0;
            for (int j = -1; j <= 1; j++) {
                for (int i = -1; i <= 1; i++) {
                    uint2 q = uint2(clamp(int(gid.x) + i, 0, int(W) - 1), clamp(int(gid.y) + j, 0, int(H) - 1));
                    float v = ss_norm1(raw.read(q).r, Q);
                    lo = min(lo, v);
                    hi = max(hi, v);
                }
            }
            float excess = max(max(lo - target, target - hi), 0.0) / max(fg - bg, 1e-3);
            out = mix(D, target, 1.0 - smoothstep(0.3, 0.7, excess));
        }
    }
    dst.write(float4(out, 0.0, 0.0, 1.0), gid);
}

/// 背景深度的种子：比周围（范围图的最远，半径盖住最大视差）近得多的算前景（权重 0，推拉时补上），其余照原深度
kernel void ss_fg_seed(texture2d<float, access::read> low [[texture(0)]],
                       texture2d<float, access::sample> range [[texture(1)]],
                       texture2d<float, access::write> out [[texture(2)]],
                       constant SSPrep &P [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    uint W = out.get_width();
    uint H = out.get_height();
    if (gid.x >= W || gid.y >= H) return;
    float d = low.read(gid).r;
    float farthest = range.sample(ssLinear, (float2(gid) + 0.5) / float2(W, H), level(0)).g;
    float fg = smoothstep(P.bg.x, P.bg.y, d - farthest);
    out.write(float4(d, d, d, 1.0 - fg), gid);
}

/// 附近 9 × 9 里最近（前景平台）和最远（断层远侧）的深度
kernel void ss_plateau(texture2d<float, access::read> low [[texture(0)]],
                       texture2d<float, access::write> out [[texture(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
    int w = int(low.get_width());
    int h = int(low.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float mx = 0.0;
    float mn = 1.0;
    for (int j = -4; j <= 4; j++) {
        for (int i = -4; i <= 4; i++) {
            float d = low.read(uint2(clamp(int(gid.x) + i, 0, w - 1), clamp(int(gid.y) + j, 0, h - 1))).r;
            mx = max(mx, d);
            mn = min(mn, d);
        }
    }
    out.write(float4(mx, mn, 0.0, 1.0), gid);
}

kernel void ss_blur_rg_h(texture2d<float, access::read> src [[texture(0)]],
                         texture2d<float, access::write> dst [[texture(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
    int w = int(src.get_width());
    int h = int(src.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float2 s = float2(0.0);
    for (int d = -3; d <= 3; d++) {
        s += src.read(uint2(clamp(int(gid.x) + d, 0, w - 1), gid.y)).rg;
    }
    dst.write(float4(s / 7.0, 0.0, 1.0), gid);
}

kernel void ss_blur_rg_v(texture2d<float, access::read> src [[texture(0)]],
                         texture2d<float, access::write> dst [[texture(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
    int w = int(src.get_width());
    int h = int(src.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float2 s = float2(0.0);
    for (int d = -3; d <= 3; d++) {
        s += src.read(uint2(gid.x, clamp(int(gid.y) + d, 0, h - 1))).rg;
    }
    dst.write(float4(s / 7.0, 0.0, 1.0), gid);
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
            float2 uv = P.crop.xy + (float2(gid) + (float2(float(i), float(j)) + 0.5) * 0.25) * cell * P.crop.zw;
            acc += ss_rgb(float3(Y.sample(ssLinear, uv, level(0)).r, C.sample(ssLinear, uv, level(0)).rg), P.range, P.toR, P.toG, P.toB);
        }
    }
    out.write(float4(acc / 16.0, 1.0), gid);
}

/// 柔光小图再模糊一遍（rgba，可分离，半径 r）：黑边里离画面远的地方用
kernel void ss_blur4_h(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       constant int &radius [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    int w = int(src.get_width());
    int h = int(src.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float4 s = float4(0.0);
    for (int d = -radius; d <= radius; d++) {
        s += src.read(uint2(clamp(int(gid.x) + d, 0, w - 1), gid.y));
    }
    dst.write(s / float(2 * radius + 1), gid);
}

kernel void ss_blur4_v(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       constant int &radius [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    int w = int(src.get_width());
    int h = int(src.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float4 s = float4(0.0);
    for (int d = -radius; d <= radius; d++) {
        s += src.read(uint2(gid.x, clamp(int(gid.y) + d, 0, h - 1)));
    }
    dst.write(s / float(2 * radius + 1), gid);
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

/// 联合双边上采样（Kopf 2007）：高分辨率的每一格看周围 4 × 4 个低分辨率深度，离得近、颜色（亮度 + 色度）和这一格像的权重大。
/// 深度的边就贴着画面里颜色变化的地方走（尾翼、天线的边；亮度一样、颜色不同的边也认得出）
kernel void ss_upsample(texture2d<float, access::read> low [[texture(0)]],
                        texture2d<float, access::sample> Y [[texture(1)]],
                        texture2d<float, access::sample> C [[texture(2)]],
                        texture2d<float, access::write> out [[texture(3)]],
                        constant SSPrep &P [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    uint W = out.get_width();
    uint H = out.get_height();
    if (gid.x >= W || gid.y >= H) return;
    int lw = int(low.get_width());
    int lh = int(low.get_height());
    float2 lsize = float2(lw, lh);
    float2 uv = (float2(gid) + 0.5) / float2(W, H);
    float2 vu = P.crop.xy + uv * P.crop.zw;
    float3 g = float3(Y.sample(ssLinear, vu, level(0)).r, C.sample(ssLinear, vu, level(0)).rg);
    float2 lp = uv * lsize - 0.5;
    float2 base = floor(lp);
    float wsum = 0.0;
    float dsum = 0.0;
    for (int j = -1; j <= 2; j++) {
        for (int i = -1; i <= 2; i++) {
            float2 c = base + float2(float(i), float(j));
            int2 ci = clamp(int2(c), int2(0), int2(lw - 1, lh - 1));
            float d = low.read(uint2(ci)).r;
            float2 cu = P.crop.xy + (float2(ci) + 0.5) / lsize * P.crop.zw;
            float3 gl = float3(Y.sample(ssLinear, cu, level(0)).r, C.sample(ssLinear, cu, level(0)).rg);
            float2 dxy = lp - c;
            float ws = exp(-dot(dxy, dxy) * 0.78);
            float3 dg = g - gl;
            float wr = max(exp(-dot(dg, dg) * 200.0), 1e-3);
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
        float2 vu = P.crop.xy + (uv + o) * P.crop.zw;
        ycc += float3(Y.sample(ssLinear, vu, level(0)).r, C.sample(ssLinear, vu, level(0)).rg);
    }
    float3 rgb = ss_rgb(ycc * 0.25, P.range, P.toR, P.toG, P.toB);
    // 前景边上 2 格的过渡带也不算背景（取周围 5 × 5 里最近的比）：不然前景的颜色渗进背景，补出来带一圈光晕
    float2 dpx = 1.0 / float2(depth.get_width(), depth.get_height());
    float dn = 0.0;
    for (int j = -2; j <= 2; j += 2) {
        for (int i = -2; i <= 2; i += 2) {
            dn = max(dn, depth.sample(ssLinear, uv + float2(float(i), float(j)) * dpx, level(0)).r);
        }
    }
    float d = dn - back.sample(ssLinear, uv, level(0)).r;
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

static float3 ss_video(texture2d<float, access::sample> Y, texture2d<float, access::sample> C, float2 u0, constant SSDraw &D) {
    float2 u = D.crop.xy + u0 * D.crop.zw;
    float3 ycc;
    if (D.flags.y > 0.5) {
        // 片源比屏幕大：一个屏幕像素的范围里取 4 个点平均（不然细节会闪、会有锯齿）
        float2 o = D.extra.xy * D.crop.zw;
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

/// 片源上取一点（双线性，便宜：边上抠图估颜色用）
static float3 ss_video_fast(texture2d<float, access::sample> Y, texture2d<float, access::sample> C, float2 u0, constant SSDraw &D) {
    float2 u = D.crop.xy + clamp(u0, 0.0, 1.0) * D.crop.zw;
    return ss_rgb(float3(Y.sample(ssLinear, u, level(0)).r, C.sample(ssLinear, u, level(0)).rg), D.range, D.toR, D.toG, D.toB);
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

/// 片源上取一点；出了片源（头挪得太远）先照着边镜像延伸（真实的纹理），再往外慢慢变成柔光
static float3 ss_video_ext(texture2d<float, access::sample> Y, texture2d<float, access::sample> C,
                           texture2d<float, access::sample> glow, float2 u, constant SSDraw &D) {
    float2 beyond = max(max(-u, u - 1.0), float2(0.0));
    float b = max(beyond.x, beyond.y);
    if (b <= 0.0) { return ss_video(Y, C, u, D); }
    float2 r = float2(u.x < 0.0 ? -u.x : (u.x > 1.0 ? 2.0 - u.x : u.x),
                      u.y < 0.0 ? -u.y : (u.y > 1.0 ? 2.0 - u.y : u.y));
    float k = smoothstep(0.02, 0.08, b);
    float3 m = ss_video(Y, C, clamp(r, 0.0, 1.0), D);
    if (k <= 0.0) { return m; }
    return mix(m, ss_glow(glow, clamp(u, 0.0, 1.0)), k);
}

/// 画面框外面（黑边）：最远那一层延伸出来的柔光，离框越远越模糊（换成预先模糊好的那张）、越暗。
/// 每个像素只取 6 次（iPad 上看宽银幕片，黑边快占半个屏，120 帧时省得多）
static float3 ss_ambient(float2 q, texture2d<float, access::sample> glow, texture2d<float, access::sample> soft,
                         constant SSDraw &D) {
    float2 ug = clamp(ss_source(q, 0.0, D), 0.0, 1.0);
    float2 outside = max(max(-q, q - 1.0), float2(0.0));
    float away = length(outside * D.rect.zw) / max(D.rect.z, D.rect.w);
    float3 near = ss_glow(glow, ug);
    float3 far = soft.sample(ssLinear, ug, level(0)).rgb;
    return mix(near, far, smoothstep(0.0, 0.12, away)) * D.extra.z * exp(-away * D.extra.w);
}

/// 画面边上 8% 的背景深度渐变到屏幕那一层（零视差）：不裁切画面，边上也基本不露出片源外面
/// （验证台上比过：4% 时零视差放在主体上、背景挪得多，边上镜像延伸的那一条会拉丝；两边一起收时近物会被拉歪，所以只收背景）
static float ss_ramp(float2 u) {
    float e = min(min(u.x, 1.0 - u.x), min(u.y, 1.0 - u.y));
    return smoothstep(0.0, 0.08, e);
}

/// 单边：只把比屏幕那一层远的（背景，跟着头走、一挪就露出片源外面）在边上往屏幕那一层收；
/// 近处的东西照常（被画面切掉一半的近物——过肩镜头的肩膀、桌边的花瓶——不会被拉歪）
static float ss_pin(float d, float ws, float2 u) {
    return d < ws ? mix(ws, d, ss_ramp(u)) : d;
}

/// 一点的深度（乘上「深度用多少」，再按 ss_pin 在边上收背景）
static float ss_dep(texture2d<float, access::sample> T, float2 u, constant SSDraw &D) {
    float k = D.head.w;
    return ss_pin(T.sample(ssLinear, u, level(0)).r * k, D.shape.y * k, u);
}

/// 边上的混色（局部抠图）：原画面里前景边上那一圈是前景、背景混的颜色 C = α·F + (1 − α)·B（抗锯齿、虚焦，常有好几个像素宽）。
/// 头一动，前景挪开，背景这边留下一道前景色的淡轮廓（鬼影）；前景那边带着一道旧背景色的边。
/// 沿视差方向前后 5 格内找断层：背景这边，F 取断层那边前景里面、B 取自己这层再往外的纯色，算 α，
/// 背景真色 = (C − αF)/(1 − α)——纹理还在原位，只是把混进来的前景色减掉；前景这边反过来减掉旧背景色。
/// 前景和背景这一刻被拉开得越多越用（头在正中时就是原画面）。验证台上：发丝、帽子边留在背景上的暗线、红点基本消掉
static float3 ss_matte(float3 c, float2 u, float wHit, float2 dd, float pull, float k,
                       texture2d<float, access::sample> Y, texture2d<float, access::sample> C,
                       texture2d<float, access::sample> depth, constant SSDraw &D) {
    float edge = 0.08 * k;
    float best = 99.0;
    float sgn = 0.0;
    float dEdge = wHit;
    for (int side = 0; side < 2; side++) {
        float s = side == 0 ? 1.0 : -1.0;
        for (int i = 1; i <= 5; i++) {
            if (float(i) >= best) { break; }
            float di = ss_dep(depth, u + s * float(i) * dd, D);
            if (fabs(di - wHit) > edge) {
                best = float(i);
                sgn = s;
                dEdge = di;
                break;
            }
        }
    }
    if (best > 5.0) { return c; }
    bool fgSide = dEdge < wHit;
    float2 uo = u + sgn * (best + 1.5) * dd;
    float2 ui = u - sgn * max(1.0, 5.0 - best) * dd;
    float ownOk = 1.0 - smoothstep(0.03, 0.06, fabs(ss_dep(depth, ui, D) - wHit) / max(k, 0.05));
    float3 other = ss_video_fast(Y, C, uo, D);
    float3 own = ss_video_fast(Y, C, ui, D);
    float3 F = fgSide ? own : other;
    float3 B = fgSide ? other : own;
    float3 fb = F - B;
    float nn = dot(fb, fb);
    float alpha = saturate(dot(c - B, fb) / max(nn, 1e-4));
    float3 bgc = alpha > 0.8 ? B : (c - alpha * F) / max(1.0 - alpha, 0.2);
    float3 fgc = alpha < 0.2 ? F : (c - (1.0 - alpha) * B) / max(alpha, 0.2);
    float3 clean = clamp(fgSide ? fgc : bgc, 0.0, 1.0);
    float disp = pull * fabs(dEdge - wHit);
    float km = smoothstep(0.5, 2.0, disp) * ownOk * smoothstep(0.004, 0.02, nn);
    return mix(c, clean, km);
}

/// 画面框里的一个点（rgb + 看见的那个面的深度）
static float4 ss_shade(float2 q, constant SSDraw &D,
                       texture2d<float, access::sample> Y, texture2d<float, access::sample> C,
                       texture2d<float, access::sample> depth, texture2d<float, access::sample> back,
                       texture2d<float, access::sample> color, texture2d<float, access::sample> range,
                       texture2d<float, access::sample> glow, texture2d<float, access::sample> plateau) {
    float k = D.head.w;
    if (k < 0.001) {
        // 深度还没好：整张当最远的一层（= 窗户效果）
        float2 u0 = ss_source(q, 0.0, D);
        return float4(D.view.w > 0.5 ? float3(0.0) : ss_video_ext(Y, C, glow, u0, D), 0.0);
    }
    // 1. 只在「附近最近 … 最远」这一段深度里（再含上屏幕那一层：画面边上的深度渐变到它），由近到远一步步找第一个对得上的面
    float2 mm = range.sample(ssLinear, ss_source(q, D.shape.y, D), level(0)).rg * k;
    float ws = D.shape.y * k;
    float top = max(min(1.0, mm.r + 0.03), min(1.0, ws + 0.02));
    float bottom = max(0.0, min(mm.g - 0.03, ws - 0.02));
    int steps = clamp(int(ceil(D.march.x * (top - bottom))), 2, 64);
    float hi = top;
    float lo = top;
    float f0 = ss_dep(depth, ss_source(q, top, D), D) - top;
    if (f0 < 0.0) {
        lo = bottom;
        for (int i = 1; i <= steps; i++) {
            float t = top - (top - bottom) * float(i) / float(steps);
            float f = ss_dep(depth, ss_source(q, t, D), D) - t;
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
            float f = ss_dep(depth, ss_source(q, m, D), D) - m;
            if (f >= 0.0) { lo = m; } else { hi = m; }
        }
    }
    float2 u = ss_source(q, lo, D);
    float wHit = ss_dep(depth, u, D);

    // 3. 落在断层的墙上吗：按深度的二维梯度（任意方向的陡坡）判，断层两边的深度沿梯度法线 ±2 格取，
    //    这一刻两边被拉开几个像素按整个断层的落差算。
    //    以前只沿视差方向看前后各 1 格：斜边上台阶的横段那几行两头落在同一侧、判不出墙，那一行被拉成一根横线（拉丝）
    float2 h = D.head.xy * float2(1.0, D.flags.z);
    float hl = length(h);
    float2 dir = hl > 1e-5 ? h / hl : float2(1.0, 0.0);
    float2 texel = 1.0 / float2(depth.get_width(), depth.get_height());
    float2 dd = dir * texel;
    float dPlus = ss_dep(depth, u + dd, D);
    float dMinus = ss_dep(depth, u - dd, D);
    float gx = 0.5 * (ss_dep(depth, u + float2(texel.x, 0.0), D) - ss_dep(depth, u - float2(texel.x, 0.0), D));
    float gy = 0.5 * (ss_dep(depth, u + float2(0.0, texel.y), D) - ss_dep(depth, u - float2(0.0, texel.y), D));
    float gm = length(float2(gx, gy));
    // 法线（格子空间，指向近的那一面）
    float2 nrm = gm > 1e-6 ? float2(gx, gy) / gm : dir;
    float dA = ss_dep(depth, u + nrm * 2.0 * texel, D);
    float dB = ss_dep(depth, u - nrm * 2.0 * texel, D);
    float dN = max(max(dA, dB), wHit);
    float dF = min(min(dA, dB), wHit);
    float drop = dN - dF;
    float apart = drop * hl * D.shape.x * length(dir * D.view.xy)
                + drop * fabs(D.shape.z * D.head.z) * D.shape.w * length((u - 0.5) * D.view.xy);
    float wall = smoothstep(D.march.z, D.march.w, apart) * smoothstep(0.02, 0.06, 2.0 * gm);

    if (D.view.w > 0.5) {
        return float4(mix(float3(wHit), float3(wHit) * float3(0.55, 0.75, 1.0), wall), wHit);
    }
    float3 rgb = ss_video_ext(Y, C, glow, u, D);
    // 边上的混色：附近有断层（前景平台比这里近、或断层远侧比这里远）才去找
    float2 pn = plateau.sample(ssLinear, u, level(0)).rg * k;
    if (wall < 0.999 && hl > 1e-4 && (pn.r - wHit > 0.08 * k || wHit - pn.g > 0.08 * k)) {
        // 深度差 1 时这一刻前景、背景被拉开几个像素（按 1280 宽的画面折算，和验证台一致）
        float pull = hl * D.shape.x * length(dir * D.view.xy) * 1280.0 / max(D.view.x, 1.0);
        rgb = ss_matte(rgb, u, wHit, dd, pull, k, Y, C, depth, D);
    }
    if (wall > 0.001) {
        // 4. 墙上（本来被前景挡着、这一刻露出来的地方）。先备一个推拉补的颜色：背景层按它自己的深度错开（不动点迭代）
        float2 ub = u;
        for (int i = 0; i < 3; i++) {
            ub = ss_source(q, ss_dep(back, ub, D), D);
        }
        float3 fill = color.sample(ssLinear, ub, level(0)).rgb;
        // 再找真实的画面：这个洞里该是「断层远那一边」那一层，它要是没被挡住会在 l = source(q, d远)。
        // 断层的边就在撞到的那一点 u 旁边（墙上，下面沿法线找准）：照着边 e 把 l 镜像过去（2e − l）= 紧挨着边、远那一侧的真实画面。
        // 这个对应只和层里的位置有关、和头在哪无关：补出来的纹理跟着那一层一起走，不会从轮廓边上「流」出来
        // （验证台上按头的位置一行行叠起来看过：以前按这一刻拉开的量平移复制，洞里的纹理比背景走得快）。
        // 镜像点撞到别的东西（深度和远侧对不上）就沿着边再往外找：1.5、2 倍。
        // 镜像的中心不放在边上，放在斜坡背景一侧的坡脚外（见下）：边上那一圈颜色是前景背景混的，用它会留一道细线
        float dfar = ss_pin(plateau.sample(ssLinear, u, level(0)).g * k, ws, u);
        float2 l = ss_source(q, dfar, D);
        // 断层的边按深度的「半高等值线」定（双线性插值在格子之间是平滑的），沿法线二分找到边上那一点当镜像的中心：
        // 不跟着格子走台阶，镜像出来的也不再逐行跳（拉丝）
        float mid = 0.5 * (dN + dF);
        float2 ea = u - nrm * 2.0 * texel;
        float2 eb = u + nrm * 2.0 * texel;
        for (int i = 0; i < 6; i++) {
            float2 em = 0.5 * (ea + eb);
            if (ss_dep(depth, em, D) > mid) { eb = em; } else { ea = em; }
        }
        float2 e = 0.5 * (ea + eb);
        // 镜像中心再挪到斜坡在背景一侧的坡脚外（深度落到「远侧 + 15% 落差」以内，再多走 1.5 格）：
        // 深度模型的边又软又偏，斜坡下半截在深度上算背景、颜色却还是人物边上那圈暗色（头发、脸的阴影边）。
        // 镜像点落进去，补出来的地方贴着原来轮廓的位置就多一道深色细线（用户截图里脸旁边那条描边）
        float2 farStep = (dMinus > dPlus ? 1.0 : -1.0) * dd;
        float footLim = dF + 0.15 * max(drop, 1e-3);
        float2 cen = e;
        for (int i = 0; i < 12; i++) {
            if (ss_dep(depth, cen, D) <= footLim) { break; }
            cen += farStep;
        }
        cen += 1.5 * farStep;
        float best = 0.0;
        float3 bestRgb = fill;
        for (int c = 0; c < 3; c++) {
            float mult = c == 0 ? 1.0 : (c == 1 ? 1.5 : 2.0);
            float2 m = cen + (cen - l) * mult;
            float inside = (m.x >= 0.0 && m.x <= 1.0 && m.y >= 0.0 && m.y <= 1.0) ? 1.0 : 0.0;
            float mv = (1.0 - smoothstep(0.05, 0.12, fabs(ss_dep(depth, m, D) - dfar))) * inside;
            if (mv > best + 0.15) {
                best = mv;
                bestRgb = ss_video(Y, C, m, D);
            }
        }
        // 离边越远越多用推拉补的（镜像出来的结构离边远了就不像了）；紧挨着洞边全用镜像（那里和真实背景接得上，没有缝）
        float dist = length((l - e) * D.view.xy);
        float nearPx = 0.04 * D.view.x;
        float wm = best * (1.0 - smoothstep(nearPx, 0.16 * D.view.x, dist)) * (1.0 - 0.08 * smoothstep(0.0, nearPx, dist));
        float3 behind = mix(fill, bestRgb, wm);
        // 5. 前景的轮廓：这一点要是前景，它在前景那一层的 uf；那里的深度过了半高就算前景（覆盖率，平滑过渡）。
        //    轮廓跟着等值线走（亚格子精度），不按「墙」的格子走台阶；前景边上的颜色也按抠图去掉旧背景
        float2 uf = ss_source(q, dN, D);
        float dl = 0.15 * max(drop, 1e-3);
        float df = ss_dep(depth, uf, D);
        float cov = drop > 0.05 * k ? smoothstep(mid - dl, mid + dl, df) : 0.0;
        if (cov > 0.001) {
            float3 fgc = ss_video_ext(Y, C, glow, uf, D);
            float pullF = hl * D.shape.x * length(dir * D.view.xy) * 1280.0 / max(D.view.x, 1.0);
            fgc = ss_matte(fgc, uf, df, dd, pullF, k, Y, C, depth, D);
            behind = mix(behind, fgc, cov);
        }
        rgb = mix(rgb, behind, wall);
        // 看见的那一面的深度（超采样按它判轮廓）：墙上按覆盖率在前景、背景之间
        wHit = mix(wHit, mix(dF, dN, cov), wall);
    }
    return float4(rgb, wHit);
}

fragment float4 ss_scene(SSVertexOut in [[stage_in]],
                         constant SSDraw &D [[buffer(0)]],
                         texture2d<float, access::sample> Y [[texture(0)]],
                         texture2d<float, access::sample> C [[texture(1)]],
                         texture2d<float, access::sample> depth [[texture(2)]],
                         texture2d<float, access::sample> back [[texture(3)]],
                         texture2d<float, access::sample> color [[texture(4)]],
                         texture2d<float, access::sample> range [[texture(5)]],
                         texture2d<float, access::sample> glow [[texture(6)]],
                         texture2d<float, access::sample> plateau [[texture(7)]],
                         texture2d<float, access::sample> soft [[texture(8)]]) {
    float2 q = (in.position.xy - D.rect.xy) / D.rect.zw;
    bool outside = q.x < 0.0 || q.x > 1.0 || q.y < 0.0 || q.y > 1.0;
    float4 res;
    if (outside) {
        res = float4(D.view.w > 0.5 ? float3(0.0) : ss_ambient(q, glow, soft, D), -1.0);
    } else {
        res = ss_shade(q, D, Y, C, depth, back, color, range, glow, plateau);
    }
    // 5. 前景的边（2 × 2 像素块里看见的深度差得多）：再取 4 个子像素（旋转网格）平均，轮廓不再一级一级
    float edge = fwidth(res.a);
    if (!outside && edge > 0.04) {
        float2 px = 1.0 / D.rect.zw;
        float3 acc = res.rgb;
        acc += ss_shade(q + float2(0.375, 0.125) * px, D, Y, C, depth, back, color, range, glow, plateau).rgb;
        acc += ss_shade(q + float2(-0.125, 0.375) * px, D, Y, C, depth, back, color, range, glow, plateau).rgb;
        acc += ss_shade(q + float2(-0.375, -0.125) * px, D, Y, C, depth, back, color, range, glow, plateau).rgb;
        acc += ss_shade(q + float2(0.125, -0.375) * px, D, Y, C, depth, back, color, range, glow, plateau).rgb;
        res.rgb = acc * 0.2;
    }
    float shade = outside ? 1.0 : ss_frame(in.position.xy, D);
    return float4(res.rgb * shade, 1.0);
}

// MARK: - Cuven Optics Lite（分隔线式的假 3D：框里的画面 + 两条黑线，人按抠像整个盖在上面、伸出画框）

struct SSLite {
    float4 rect;    // 画面在屏幕上的位置（像素）：x、y、宽、高
    float4 window;  // 看得见背景的那一块（画面里的比例）：x0、y0、x1、y1
    float4 bars;    // x、y 两条分隔线的中心（画面宽的比例），z 半宽，w 1：画分隔线
    float4 range;
    float4 toR;
    float4 toG;
    float4 toB;
    float4 crop;    // 片源里真正的画面（去掉烧进去的黑边）：x、y、宽、高（0…1）
    float4 flags;   // x 1：有人像抠图, y 分隔线的亮度（0 黑）, z 1：片源比屏幕大（4 点取样）, w 人像跳不跳出来（0…1，渐变）
    float4 extra;   // x、y 一个屏幕像素在片源里的 1/4（4 点取样的偏移）
    float4 subject; // 通用主体：x 1：有抠图, y、z 抠图要平移多少（画面坐标；跟不上帧率时按重心插出来的）, w 跳不跳出来（0…1，渐变）
};

/// 这一点的人像、通用主体抠图（没有的那一路是 0）
static float2 ss_lite_masks(texture2d<float, access::sample> matte, texture2d<float, access::sample> subject, float2 q,
                            constant SSLite &L) {
    float p = L.flags.x > 0.5 ? matte.sample(ssLinear, q, level(0)).r : 0.0;
    float s = 0.0;
    if (L.subject.x > 0.5) {
        float2 qs = q - L.subject.yz;
        if (qs.x >= 0.0 && qs.x <= 1.0 && qs.y >= 0.0 && qs.y <= 1.0) {
            s = subject.sample(ssLinear, qs, level(0)).r;
        }
    }
    return float2(p, s);
}

/// 片源上取一点（和 ss_video 一样：大片源 4 点平均，小片源亮度按 Catmull-Rom 放大）
static float3 ss_lite_video(texture2d<float, access::sample> Y, texture2d<float, access::sample> C, float2 q, constant SSLite &L) {
    float2 u = L.crop.xy + clamp(q, 0.0, 1.0) * L.crop.zw;
    float3 ycc;
    if (L.flags.z > 0.5) {
        float2 o = L.extra.xy * L.crop.zw;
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
    return ss_rgb(ycc, L.range, L.toR, L.toG, L.toB);
}

/// 抠图的时间稳定：和上一张差得少（边上那几格来回闪）就混一半上一张，差得多（人真的动了）就用这一张——不拖影
kernel void ol_stabilize(texture2d<float, access::read> raw [[texture(0)]],
                         texture2d<float, access::read> prev [[texture(1)]],
                         texture2d<float, access::write> out [[texture(2)]],
                         constant float &keep [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    float r = raw.read(gid).r;
    float p = prev.read(min(gid, uint2(prev.get_width() - 1, prev.get_height() - 1))).r;
    float w = keep * (1.0 - smoothstep(0.12, 0.35, fabs(r - p)));
    out.write(float4(mix(r, p, w), 0.0, 0.0, 1.0), gid);
}

fragment float4 ss_lite(SSVertexOut in [[stage_in]],
                        constant SSLite &L [[buffer(0)]],
                        texture2d<float, access::sample> Y [[texture(0)]],
                        texture2d<float, access::sample> C [[texture(1)]],
                        texture2d<float, access::sample> matte [[texture(2)]],
                        texture2d<float, access::sample> subject [[texture(3)]]) {
    float2 q = (in.position.xy - L.rect.xy) / L.rect.zw;
    if (q.x < 0.0 || q.x > 1.0 || q.y < 0.0 || q.y > 1.0) {
        return float4(0.0, 0.0, 0.0, 1.0);
    }
    float3 v = ss_lite_video(Y, C, q, L);
    // 一个屏幕像素在画面里多大（边上 1 像素平滑过渡，不起锯齿）
    float px = 1.0 / L.rect.z;
    float py = 1.0 / L.rect.w;
    float wx = smoothstep(L.window.x - px, L.window.x + px, q.x) * (1.0 - smoothstep(L.window.z - px, L.window.z + px, q.x));
    float wy = smoothstep(L.window.y - py, L.window.y + py, q.y) * (1.0 - smoothstep(L.window.w - py, L.window.w + py, q.y));
    float win = wx * wy;
    float3 bg = v * win;
    float bar = 0.0;
    if (L.bars.w > 0.5) {
        float b1 = 1.0 - smoothstep(L.bars.z - px, L.bars.z + px, fabs(q.x - L.bars.x));
        float b2 = 1.0 - smoothstep(L.bars.z - px, L.bars.z + px, fabs(q.x - L.bars.y));
        bar = max(b1, b2) * wy;
        bg = mix(bg, float3(L.flags.y), bar);
    }
    // 框里、不在分隔线上：背景就是画面本身，人盖不盖都一样，不用看抠图
    float need = max(1.0 - win, bar);
    bool person = L.flags.x > 0.5 && L.flags.w > 0.001;
    bool thing = L.subject.x > 0.5 && L.subject.w > 0.001;
    if ((!person && !thing) || need < 0.001) {
        return float4(bg, 1.0);
    }
    // 人、通用主体：抠图覆盖去掉黑边以后的画面，和 q 同一个坐标（主体那张按插出来的位移挪过）。两路取大的；
    // 盖在黑边、分隔线上时边收紧一点（软边留着，不起毛）；各自够大才跳出来，按时间渐变
    float2 pm = ss_lite_masks(matte, subject, q, L);
    // 两路各自按时间的淡入淡出（没开的那一路算 0）
    float wp = person ? L.flags.w : 0.0;
    float wt = thing ? L.subject.w : 0.0;
    float ap = smoothstep(0.3, 0.75, pm.x);
    float at = smoothstep(0.3, 0.75, pm.y);
    float cp = ap * wp;
    float ct = at * wt;
    float m = max(cp, ct);
    // 这一点被盖住多少（去色用）：是抠图本身的覆盖度，和淡入淡出无关——只被一路盖住的点就是那一路的覆盖度；
    // 两路都盖着的点，一路淡出时从「两路里大的」连续退到「还在的那一路」。审查两轮定下来的：第一版按「这一路开没开」
    // 硬切，一路淡出的那一秒多里另一路人边的光晕回来、淡到头那一帧跳一下；第二版拿整体的淡入淡出去除，
    // 只被淡得多的那一路盖住的点覆盖度被算小、减过头，淡入淡出中间描出一圈亮边
    float a = max(ap * min(1.0, wp / max(ct, 1e-3)), at * min(1.0, wt / max(cp, 1e-3)));
    // 片源的上下边：人在那里被画面的边切断，伸进黑边的那一截往边上淡掉，不是一刀齐
    m *= smoothstep(0.0, 0.035, min(q.y, 1.0 - q.y));
    float3 fg = v;
    if (m > 0.01 && a < 0.97) {
        // 软边上的颜色 = 人 × a + 背景 × (1 − a)：背景取抠图往外 2.5 格那一点的画面，减掉，
        // 盖到黑边、分隔线上就不带一圈天空、墙的光晕。
        // 透明度用和贴上去同一个 a，不用放大后的糊抠图：验证台（合成画面，真实前景、透明度已知）上，
        // 用糊抠图时人里面那一圈也小于 1、被减暗（边带误差 0.105，比不去色的 0.068 还差）；用 a 是 0.051，10 张张张更好
        float2 mt = L.flags.x > 0.5 ? 1.0 / float2(matte.get_width(), matte.get_height())
                                    : 1.0 / float2(subject.get_width(), subject.get_height());
        float2 ex = ss_lite_masks(matte, subject, q + float2(mt.x, 0.0), L) - ss_lite_masks(matte, subject, q - float2(mt.x, 0.0), L);
        float2 ey = ss_lite_masks(matte, subject, q + float2(0.0, mt.y), L) - ss_lite_masks(matte, subject, q - float2(0.0, mt.y), L);
        // 用占上风的那一路的梯度
        bool usePerson = ap * wp >= at * wt;
        float gx = usePerson ? ex.x : ex.y;
        float gy = usePerson ? ey.x : ey.y;
        float gl = length(float2(gx, gy));
        if (gl > 1e-4) {
            float3 B = ss_lite_video(Y, C, q - float2(gx, gy) / gl * 2.5 * mt, L);
            fg = clamp((v - (1.0 - a) * B) / max(a, 0.25), 0.0, 1.0);
        }
    }
    return float4(mix(bg, fg, m), 1.0);
}
