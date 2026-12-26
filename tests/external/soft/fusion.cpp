// 「两层合成」在 Linux 上要的、又得快的那两样（tests/external/fusion.swift 叫它）：
//  · 合成：App 里那个着色器（EngineFusion.metal）当 C++ 编，在处理器上一格一格地跑；
//  · 编码：10 位的 HEVC，每一块都是原样的采样（PCM），一个点都不差
#include "../../../ios/Cuven/External/Engine/EngineFusion.metal"
#include <cstring>
#include <vector>

typedef std::vector<ushort> Plane;

/// 一幅 yuv420p10le → 亮度一个平面、色度两个分量交错，值放在 16 位里靠上的那一头：和手机解出来的一样
static void lay(const ushort *from, uint w, uint h, Plane &y, Plane &c) {
    const size_t n = size_t(w) * h, m = n / 4;
    y.resize(n);
    c.resize(m * 2);
    for (size_t i = 0; i < n; i++) y[i] = ushort(from[i] << 6);
    for (size_t i = 0; i < m; i++) { c[2 * i] = ushort(from[n + i] << 6); c[2 * i + 1] = ushort(from[n + m + i] << 6); }
}

/// p：基础层、增强层各一幅，出来的亮度、色度，后面是那几张表。layered = 0：没有增强层
extern "C" void cuven_fuse(const void *const *p, int width, int height, int layered) {
    typedef texture2d<float, access::read> In;
    typedef texture2d<float, access::write> Out;
    const uint w = uint(width), h = uint(height), on = uint(layered);
    static thread_local Plane by, bc, ey, ec;
    lay((const ushort *)p[0], w, h, by, bc);
    if (layered) lay((const ushort *)p[1], w / 2, h / 2, ey, ec); else { ey.assign(size_t(w) * h / 4, 0); ec.assign(size_t(w) * h / 8, 0); }
    const In tby { by.data(), w, h, 1 }, tbc { bc.data(), w / 2, h / 2, 2 }, tey { ey.data(), w / 2, h / 2, 1 }, tec { ec.data(), w / 4, h / 4, 2 };
    const Out oy { (ushort *)p[2], w, h, 1 }, oc { (ushort *)p[3], w / 2, h / 2, 2 };
    for (uint y = 0; y < h / 2; y++) {
        for (uint x = 0; x < w / 2; x++) {
            fusionCompose(tby, tbc, tey, tec, oy, oc, on, (const ushort *)p[4], (const uchar *)p[5], (const float *)p[6], (const float *)p[7], (const int *)p[8], uint2(x, y));
        }
    }
}

// ── 无损的 HEVC ──────────────────────────────────────────────────

namespace {
struct Bits {
    std::vector<uint8_t> d;
    uint32_t byte = 0;
    int n = 0;
    void bit(uint32_t v) { byte = byte << 1 | (v & 1); if (++n == 8) { d.push_back(uint8_t(byte)); byte = 0; n = 0; } }
    void u(int count, uint32_t v) { for (int i = count - 1; i >= 0; i--) bit(v >> i); }
    void ue(uint32_t v) { int k = 32 - __builtin_clz(v + 1); u(k - 1, 0); u(k, v + 1); }
    void zeros() { while (n) bit(0); }
    void stop() { bit(1); zeros(); }
};

/// 算术编码里用得到的只有两样：一种总是猜得中的、和「到此为止」
struct Coder {
    Bits &out;
    uint32_t low = 0, range = 510;
    int waiting = 0;
    bool first = true;
    void start() { low = 0; range = 510; waiting = 0; first = true; }
    void put(uint32_t b) { if (first) first = false; else out.bit(b); while (waiting) { out.bit(1 - b); waiting--; } }
    void renorm() {
        while (range < 256) {
            if (low < 256) put(0); else if (low >= 512) { low -= 512; put(1); } else { low -= 256; waiting++; }
            range <<= 1;
            low <<= 1;
        }
    }
    void likely(int &state) {
        // 表 9-52 里 qRangeIdx = 3 的那一列：刚开头，range 总在 448 以上
        static const uint8_t lps[63] = { 240, 227, 216, 205, 195, 185, 175, 166, 158, 150, 142, 135, 128, 122, 116, 110, 104, 99, 94, 89, 85, 80, 76, 72, 69, 65, 62, 59, 56, 53, 50, 48,
            45, 43, 41, 39, 37, 35, 33, 31, 30, 28, 27, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14, 14, 13, 12, 12, 11, 11, 10, 9 };
        range -= lps[state];
        if (state < 62) state++;
        renorm();
    }
    void end(bool yes) {
        range -= 2;
        if (!yes) return renorm();
        low += range;
        range = 2;
        renorm();
        put(low >> 9 & 1);
        out.u(2, (low >> 7 & 3) | 1);
        out.zeros();
    }
};

void profile(Bits &b) {
    b.u(8, 2); b.u(32, 0x20000000); b.u(4, 9); b.u(32, 0); b.u(12, 0); b.u(8, 150);
}

/// 头两个字节 + 内容，三个连着的字节像起始码的中间垫一个
int nal(int type, const Bits &b, uint8_t *out) {
    uint8_t *p = out;
    *p++ = uint8_t(type << 1);
    *p++ = 1;
    int zero = 0;
    for (uint8_t v : b.d) {
        if (zero >= 2 && v <= 3) { *p++ = 3; zero = 0; }
        *p++ = v;
        zero = v ? 0 : zero + 1;
    }
    return int(p - out);
}
}

/// VPS、SPS、PPS 一个挨一个，sizes 是各多长
extern "C" void cuven_sets(int width, int height, uint8_t *out, int *sizes) {
    Bits v, s, p;
    v.u(4, 0); v.u(2, 3); v.u(6, 0); v.u(3, 0); v.u(1, 1); v.u(16, 0xFFFF);
    profile(v);
    v.u(1, 1); v.ue(0); v.ue(0); v.ue(0); v.u(6, 0); v.ue(0); v.u(2, 0);
    v.stop();
    const int w = (width + 15) & ~15, h = (height + 15) & ~15;
    s.u(4, 0); s.u(3, 0); s.u(1, 1);
    profile(s);
    s.ue(0); s.ue(1); s.ue(w); s.ue(h);
    s.u(1, 1); s.ue(0); s.ue((w - width) / 2); s.ue(0); s.ue((h - height) / 2);
    s.ue(2); s.ue(2); s.ue(12);                              // 10 位；显示的先后写 16 位
    s.u(1, 1); s.ue(0); s.ue(0); s.ue(0);
    s.ue(1); s.ue(0); s.ue(0); s.ue(2); s.ue(0); s.ue(0);    // 一块 16x16，不再分
    s.u(3, 0);
    s.u(1, 1); s.u(4, 9); s.u(4, 9); s.ue(1); s.ue(0); s.u(1, 1);
    s.ue(0); s.u(5, 0);
    s.stop();
    p.ue(0); p.ue(0); p.u(7, 0); p.ue(0); p.ue(0); p.ue(0); p.u(3, 0); p.ue(0); p.ue(0); p.u(7, 0);
    p.u(1, 1); p.u(2, 1); p.u(2, 0); p.ue(0); p.u(2, 0);     // 不要去块滤波
    p.stop();
    const Bits *all[3] = { &v, &s, &p };
    for (int i = 0; i < 3; i++) { sizes[i] = nal(32 + i, *all[i], out); out += sizes[i]; }
}

/// 一幅 P010 → 一个 NAL，回多长。number：这一组里显示的先后；key = 0 的标成普通的帧（其实也不参考谁）
extern "C" int cuven_picture(const uint8_t *y, const uint8_t *uv, int strideY, int strideC, int width, int height, int key, int number, uint8_t *out) {
    Bits b;
    b.d.reserve(size_t(width + 16) * (height + 16) * 2);
    b.u(1, 1);
    if (key) b.u(1, 0);
    b.ue(0); b.ue(2);
    if (!key) { b.u(16, uint32_t(number) & 0xFFFF); b.u(1, 0); b.ue(0); b.ue(0); }
    b.ue(0);
    b.stop();
    Coder c { b };
    int state = 0;
    const int columns = (width + 15) / 16, rows = (height + 15) / 16;
    auto sample = [](const uint8_t *p, int stride, int x, int y) { ushort v; std::memcpy(&v, p + size_t(y) * stride + x * 2, 2); return uint32_t(v >> 6); };
    for (int r = 0; r < rows; r++) for (int k = 0; k < columns; k++) {
        c.likely(state);
        c.end(true);
        for (int j = 0; j < 16; j++) for (int i = 0; i < 16; i++) b.u(10, sample(y, strideY, std::min(k * 16 + i, width - 1), std::min(r * 16 + j, height - 1)));
        for (int n = 0; n < 2; n++) for (int j = 0; j < 8; j++) for (int i = 0; i < 8; i++) b.u(10, sample(uv, strideC, std::min(k * 8 + i, width / 2 - 1) * 2 + n, std::min(r * 8 + j, height / 2 - 1)));
        c.start();
        c.end(r == rows - 1 && k == columns - 1);
    }
    return nal(key ? 19 : 1, b, out);
}
