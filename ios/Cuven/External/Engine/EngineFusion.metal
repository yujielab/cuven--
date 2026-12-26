#include <metal_stdlib>
using namespace metal;

// 双层的杜比视界合成一幅：基础层照曲线映射过去，加上放大了一倍的增强层（残差），收成 10 位。
// 表都是算好了送来的（EngineFusion.swift 的 FusionTables），算法照 ETSI GS CCM 001 V1.1.1 的 5.4 节和附录 B。
// 一次算一小格：四个亮度、一对色度。增强层的亮度和基础层的色度一样大，所以 at 也正好是它在那里的位置。
// tests/external/ 会把这个文件当 C++ 编一遍、逐点核对：只用得到两边都有的写法

/// 横着放大一倍，新添的那些列用的八个系数
constant int wide[8] = { 22, 94, -524, 2456, 2456, -524, 94, 22 };

/// 10 位的值，存在 16 位里靠上的那一头
static int value(float v) { return int(v * 65535.0f + 0.5f) >> 6; }
static float stored(int v) { return float(v << 6) / 65535.0f; }
static int narrow(int v) { return clamp(v, 0, 65535); }

/// 出了边的用最边上的
static uint2 inside(int x, int y, uint w, uint h) { return uint2(uint(clamp(x, 0, int(w) - 1)), uint(clamp(y, 0, int(h) - 1))); }

/// 映射出来的 16 位的值加上残差，收成 10 位
static int joined(int v, int r) { return min(1023, (max(0, v + r) + 32) >> 6); }

/// 多元回归：三个分量一起算出一个色度。m：常数项，一次、二次、三次的各七个系数
static int mixed(constant float *m, float a, float b, float c) {
    float t[7] = { a, b, c, a * b, a * c, b * c, a * b * c };
    float sum = m[0];
    for (int i = 0; i < 7; i++) sum += t[i] * (m[1 + i] + t[i] * (m[8 + i] + t[i] * m[15 + i]));
    return int(clamp(sum * 65536.0f, 0.0f, 65535.0f));
}

kernel void fusionCompose(texture2d<float, access::read> baseY [[texture(0)]],
                          texture2d<float, access::read> baseC [[texture(1)]],
                          texture2d<float, access::read> extraY [[texture(2)]],
                          texture2d<float, access::read> extraC [[texture(3)]],
                          texture2d<float, access::write> outY [[texture(4)]],
                          texture2d<float, access::write> outC [[texture(5)]],
                          constant uint &layered [[buffer(0)]],
                          constant ushort *curves [[buffer(1)]],
                          constant uchar *parts [[buffer(2)]],
                          constant float *mixes [[buffer(3)]],
                          constant float *bounds [[buffer(4)]],
                          constant int *residual [[buffer(5)]],
                          uint2 at [[thread_position_in_grid]]) {
    const int x = int(at.x), y = int(at.y);

    // 增强层，放大一倍。先竖着，再横着：正对着的那一列原样，新添的那一列由左右八列合出来
    int ry[2][2] = { { 0, 0 }, { 0, 0 } }, rc[2] = { 0, 0 };
    if (layered != 0) {
        const uint w = extraY.get_width(), h = extraY.get_height();
        int sum[2] = { 0, 0 };
        for (int k = 0; k < 8; k++) {
            int e[5];
            for (int j = 0; j < 5; j++) e[j] = value(extraY.read(inside(x - 3 + k, y - 2 + j, w, h)).x);
            const int up = narrow((-3 * e[0] + 29 * e[1] + 111 * e[2] - 9 * e[3] + 64) >> 7);
            const int down = narrow((-9 * e[1] + 111 * e[2] + 29 * e[3] - 3 * e[4] + 64) >> 7);
            if (k == 3) { ry[0][0] = up; ry[1][0] = down; }
            sum[0] += wide[k] * up;
            sum[1] += wide[k] * down;
        }
        for (int j = 0; j < 2; j++) {
            ry[j][1] = narrow((sum[j] + 2048) >> 12);
            for (int i = 0; i < 2; i++) ry[j][i] = residual[min(ry[j][i], 2047)];
        }

        const uint cw = extraC.get_width(), ch = extraC.get_height();
        const int cx = x >> 1, cy = y >> 1, odd = x & 1, near = (y & 1) != 0 ? cy + 1 : cy - 1;
        int c[2] = { 0, 0 };
        for (int k = odd != 0 ? 0 : 3; k < (odd != 0 ? 8 : 4); k++) {
            const float4 p = extraC.read(inside(cx - 3 + k, cy, cw, ch)), q = extraC.read(inside(cx - 3 + k, near, cw, ch));
            const int u = narrow((192 * value(p.x) + 64 * value(q.x) + 128) >> 8), v = narrow((192 * value(p.y) + 64 * value(q.y) + 128) >> 8);
            c[0] += odd != 0 ? wide[k] * u : u;
            c[1] += odd != 0 ? wide[k] * v : v;
        }
        for (int i = 0; i < 2; i++) {
            if (odd != 0) c[i] = narrow((c[i] + 2048) >> 12);
            rc[i] = residual[(i + 1) * 2048 + min(c[i], 2047)];
        }
    }

    // 亮度：查表。顺手缩小一半，色度的多元回归要用
    int small = 0;
    for (int j = 0; j < 2; j++) {
        const uint row = uint(2 * y + j);
        const int left = value(baseY.read(uint2(uint(max(2 * x - 1, 0)), row)).x);
        const int a = value(baseY.read(uint2(uint(2 * x), row)).x), b = value(baseY.read(uint2(uint(2 * x + 1), row)).x);
        small += (left + 2 * a + b + 2) >> 2;
        outY.write(float4(stored(joined(int(curves[a]), ry[j][0])), 0.0f, 0.0f, 1.0f), uint2(uint(2 * x), row));
        outY.write(float4(stored(joined(int(curves[b]), ry[j][1])), 0.0f, 0.0f, 1.0f), uint2(uint(2 * x + 1), row));
    }
    small = (small + 1) >> 1;

    // 色度：查表，或者三个分量一起算
    const float4 p = baseC.read(at);
    const int s[2] = { value(p.x), value(p.y) };
    int c[2];
    for (int i = 0; i < 2; i++) {
        const int part = int(parts[(i + 1) * 1024 + s[i]]);
        const int v = part == 255 ? int(curves[(i + 1) * 1024 + s[i]])
            : mixed(mixes + (i * 8 + part) * 22, clamp(float(small), bounds[0], bounds[1]) / 1024.0f, clamp(float(s[0]), bounds[2], bounds[3]) / 1024.0f,
                    clamp(float(s[1]), bounds[4], bounds[5]) / 1024.0f);
        c[i] = joined(v, rc[i]);
    }
    outC.write(float4(stored(c[0]), stored(c[1]), 0.0f, 1.0f), at);
}
