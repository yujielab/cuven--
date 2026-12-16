#include <metal_stdlib>
using namespace metal;

// 视差观影的空间场景（Core/Spatial/SpatialRenderer.swift 用；函数名都带 ss_ 前缀）。照 Apple 空间场景的做法：
// 单张画面估出深度 → 拆成两层（前景：原画面贴在按深度起伏的网格上；背景：把前景挖掉、用四周的背景补上）→
// 按头的位置把两层各自按深度错开、深度测试决定谁挡谁。
//
// 每一张做了深度的片源帧（计算着色器，518 × 392）：
//   ss_depth_norm  模型出来的相对逆深度按这一帧的 2%–98% 分位拉到 0（远）…1（近），和上一张按差异加权混一点（压闪烁；切镜头不混）
//   ss_min_h/v     背景深度：取周围最远的（逆深度的最小值），前景的轮廓被四周的背景吃掉
//   ss_box_h/v     再抹平一点，且不比原深度近
//   ss_bg_seed     缩小的 RGB + 「这里是不是背景」（原深度和背景深度差不多才算）
//   ss_pull/push   推拉补洞（Gortler 1996）：只用背景像素一层层缩小再放大，填进前景挖掉的地方
// 每次刷新（渲染）：
//   ss_mesh        两张网格共用：每个三角形的三个顶点各取深度，按深度挪位置；前景网格里跨着深度断层、这一刻会被拉开的三角形
//                  整个丢掉（撕开），露出后面的背景层。头在正中时一个都不丢，画面和原片一模一样
//   ss_fg / ss_bg  前景取原片（全分辨率 Y/CbCr，亮度锐利取样），背景取补好的背景；四边一圈暗边当窗框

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
    float4 head;    // x、y 头的偏移（x 向右、y 向下，−1…1），z 凑近多少（1 − 远近，±0.3），w 深度用多少（0：整张在最远处 … 1）
    float4 shape;   // x 视差量 A, y 屏幕所在的深度 ws, z 凑近时按深度缩放的系数, w 整体放大（给挪动留余量）
    float4 grid;    // x 列数, y 行数（格子）, z 深度差多少以上才算断层, w 拉开多少像素以上才撕开
    float4 view;    // x、y 窗口（画面框）宽高（像素）, z 暗边宽（像素）, w 1：显示深度图
    float4 rect;    // x、y 窗口左上角（像素）, z、w 宽高（像素）
    float4 range;
    float4 toR;
    float4 toG;
    float4 toB;
    float4 flags;   // x 1：前景（会撕开）, y 深度偏一点（背景层往后放）, z 上下方向的视差系数, w 没用
};

struct SSVertexOut {
    float4 position [[position]];
    float2 uv;
    float depth;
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
    float keep = 0.0;
    if (P.norm.z > 0.0) {
        uint2 q = min(gid, uint2(prev.get_width() - 1, prev.get_height() - 1));
        float p = prev.read(q).r;
        // 差得少（闪烁）才混；差得多（东西在动）直接用新的，不拖影
        keep = P.norm.z * (1.0 - smoothstep(P.norm.w, P.norm.w * 3.0, fabs(n - p)));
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

/// 背景层的种子：这一格的颜色（4 次双线性取样平均）+ 它算不算背景（a：1 是背景，0 是要补的前景）
kernel void ss_bg_seed(texture2d<float, access::sample> Y [[texture(0)]],
                       texture2d<float, access::sample> C [[texture(1)]],
                       texture2d<float, access::read> depth [[texture(2)]],
                       texture2d<float, access::read> back [[texture(3)]],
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
    uint2 q = min(gid * uint2(depth.get_width(), depth.get_height()) / uint2(W, H),
                  uint2(depth.get_width() - 1, depth.get_height() - 1));
    float d = depth.read(q).r - back.read(q).r;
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

// MARK: - 渲染（每次刷新）

/// 一个点按深度放到窗口里（−1…1，y 向下）：整体放大一点，凑近时近的变大、远的变小，再按头的位置错开——
/// 比屏幕远的（深度 < ws）跟着头走，比屏幕近的反着走，像隔着一扇窗看
static float2 ss_place(float2 uv, float w, constant SSDraw &D) {
    float ws = D.shape.y;
    float2 p = uv * 2.0 - 1.0;
    p *= D.shape.w * (1.0 + D.shape.z * D.head.z * (w - ws));
    float2 h = D.head.xy * float2(1.0, D.flags.z);
    return p + h * (2.0 * D.shape.x * (ws - w));
}

vertex SSVertexOut ss_mesh(uint vid [[vertex_id]],
                           constant SSDraw &D [[buffer(0)]],
                           texture2d<float, access::sample> depth [[texture(0)]]) {
    uint cols = uint(D.grid.x);
    uint tri = vid / 3u;
    uint corner = vid - tri * 3u;
    uint cell = tri >> 1;
    uint second = tri & 1u;
    float2 base = float2(float(cell % cols), float(cell / cols));
    // 一格两个三角形：(0,0)(1,0)(0,1) 和 (1,0)(1,1)(0,1)
    float2 k0 = second == 0u ? float2(0.0, 0.0) : float2(1.0, 0.0);
    float2 k1 = second == 0u ? float2(1.0, 0.0) : float2(1.0, 1.0);
    float2 k2 = float2(0.0, 1.0);
    float2 inv = 1.0 / D.grid.xy;
    float2 u0 = (base + k0) * inv;
    float2 u1 = (base + k1) * inv;
    float2 u2 = (base + k2) * inv;
    // 深度还没好（刚打开、刚拖过进度条）时整张当最远的一层（= 窗户效果），好了以后慢慢鼓起来
    float d0 = depth.sample(ssLinear, u0, level(0)).r * D.head.w;
    float d1 = depth.sample(ssLinear, u1, level(0)).r * D.head.w;
    float d2 = depth.sample(ssLinear, u2, level(0)).r * D.head.w;
    float2 uv = corner == 0u ? u0 : (corner == 1u ? u1 : u2);
    float d = corner == 0u ? d0 : (corner == 1u ? d1 : d2);
    SSVertexOut o;
    o.uv = uv;
    o.depth = d;
    if (D.flags.x > 0.5) {
        // 撕开：三个顶点算的是同一个三角形、同一组数，结论一样（要丢就三个一起丢）
        float dw = max(d0, max(d1, d2)) - min(d0, min(d1, d2));
        float2 h = D.head.xy * float2(1.0, D.flags.z);
        float2 apart = h * (D.shape.x * dw) * D.view.xy;
        float zoomApart = D.shape.w * D.shape.z * fabs(D.head.z) * dw * length((u0 * 2.0 - 1.0) * D.view.xy * 0.5);
        if (dw > D.grid.z && length(apart) + zoomApart > D.grid.w) {
            o.position = float4(2.0, 2.0, 2.0, 1.0);
            return o;
        }
    }
    float2 p = ss_place(uv, d, D);
    o.position = float4(p.x, -p.y, saturate(0.5 - 0.45 * d + D.flags.y), 1.0);
    return o;
}

/// 四边一圈暗边（像窗框；和第 1 步窗户效果的那圈一样：边上暗 60%，往里 18 点渐渐没有）
static float ss_frame(float2 px, constant SSDraw &D) {
    float2 a = px - D.rect.xy;
    float2 b = D.rect.xy + D.rect.zw - px;
    float e = min(min(a.x, a.y), min(b.x, b.y));
    return 1.0 - 0.6 * (1.0 - saturate(e / max(1.0, D.view.z)));
}

fragment float4 ss_fg(SSVertexOut in [[stage_in]],
                      constant SSDraw &D [[buffer(0)]],
                      texture2d<float, access::sample> Y [[texture(0)]],
                      texture2d<float, access::sample> C [[texture(1)]]) {
    float3 rgb;
    if (D.view.w > 0.5) {
        rgb = float3(in.depth);
    } else {
        float3 ycc = float3(ss_y_sharp(Y, in.uv), C.sample(ssLinear, in.uv, level(0)).rg);
        rgb = ss_rgb(ycc, D.range, D.toR, D.toG, D.toB);
    }
    return float4(rgb * ss_frame(in.position.xy, D), 1.0);
}

fragment float4 ss_bg(SSVertexOut in [[stage_in]],
                      constant SSDraw &D [[buffer(0)]],
                      texture2d<float, access::sample> back [[texture(0)]]) {
    // 深度图模式下背景层染一点蓝，看得出哪里是补出来的
    float3 rgb = D.view.w > 0.5 ? float3(in.depth) * float3(0.55, 0.75, 1.0) : back.sample(ssLinear, in.uv, level(0)).rgb;
    return float4(rgb * ss_frame(in.position.xy, D), 1.0);
}
