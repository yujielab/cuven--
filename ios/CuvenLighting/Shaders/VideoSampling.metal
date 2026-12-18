#include <metal_stdlib>
#include "LightingShaderTypes.h"
using namespace metal;

// Stage 1 — video frame → light map.
//
// Input: the decoded frame from AVPlayerItemVideoOutput, wrapped as a texture through CVMetalTextureCache
// (BGRA, already scaled down by the video output; no CPU copy). Output: a 64 × 36 RGBA16F light map in linear light,
// alpha = the brightest luminance found inside the texel.
//
// Each light-map texel looks at a 4 × 4 grid of bilinear taps across its footprint. Bright taps weigh up to 7× more
// than dark ones, so a lamp, a flame or a neon tube keeps its own colour instead of being averaged into the dark
// around it ("preserve localized light sources"). Works for any input size: if the output were not scaled down,
// the taps simply skip pixels and the temporal smoothing downstream hides the aliasing.
kernel void cuven_sampleVideo(texture2d<float, access::sample> video [[texture(0)]],
                              texture2d<float, access::write> lightmap [[texture(1)]],
                              uint2 gid [[thread_position_in_grid]])
{
    const uint w = lightmap.get_width();
    const uint h = lightmap.get_height();
    if (gid.x >= w || gid.y >= h) { return; }

    constexpr sampler linearClamp(coord::normalized, address::clamp_to_edge, filter::linear);
    const float2 cell = 1.0f / float2(float(w), float(h));
    const float2 origin = float2(gid) * cell;

    float3 sum = float3(0.0f);
    float weightSum = 0.0f;
    float peak = 0.0f;
    for (int j = 0; j < 4; ++j) {
        for (int i = 0; i < 4; ++i) {
            const float2 uv = origin + (float2(float(i), float(j)) + 0.5f) * 0.25f * cell;
            const float3 c = cuven::toLinear(saturate(video.sample(linearClamp, uv, level(0.0f)).rgb));
            const float l = cuven::luma(c);
            const float weight = 1.0f + 6.0f * smoothstep(0.2f, 0.85f, l);
            sum += c * weight;
            weightSum += weight;
            peak = max(peak, l);
        }
    }
    lightmap.write(float4(sum / weightSum, peak), gid);
}

// HDR / Dolby Vision — the decoder's own 10-bit frame → the same raw light map, in SDR-referred linear light.
//
// The video output on an HDR item asks for the decoder's native 4:2:0 10-bit planes and no colour conversion (an 8-bit
// or Rec. 709 output changed the picture on screen: overexposed, or green for Dolby Vision 5). The conversion happens
// here instead, per tap, before anything is averaged (light adds up in linear light, not in PQ code values):
//   kind 0  PQ, BT.2020 (HDR10; Dolby Vision 8.1 reads its HDR10 base layer)
//   kind 1  HLG, BT.2020 (Dolby Vision 8.4 too): inverse OETF, then the OOTF of a 1000-nit display (system gamma 1.2)
//   kind 2  Dolby Vision 5, IPT-PQ-c2: IPT → L′M′S′ → PQ → LMS → BT.2020 (the per-frame reshaping in its metadata is
//           not applied — close enough for light; without this step the picture reads green and magenta)
// then BT.2020 → BT.709, 203 nits (HDR reference white) = 1.0, and a soft knee above 0.75 so a sunlit sky or a lamp
// stays a light instead of washing the whole panel white. The frame is full size here (the output is not scaled), so
// each texel takes 6 × 6 taps instead of 4 × 4; bright taps weigh up the same way as in cuven_sampleVideo.
namespace {

inline float3 pqToNits(float3 e) {
    const float m1 = 0.1593017578125f, m2 = 78.84375f, c1 = 0.8359375f, c2 = 18.8515625f, c3 = 18.6875f;
    const float3 p = pow(max(e, float3(0.0f)), float3(1.0f / m2));
    return 10000.0f * pow(max(p - c1, float3(0.0f)) / max(c2 - c3 * p, float3(1e-6f)), float3(1.0f / m1));
}

inline float3 hlgToNits(float3 e) {
    const float a = 0.17883277f, b = 0.28466892f, c = 0.55991073f;
    const float3 lo = e * e / 3.0f;
    const float3 hi = (exp((e - c) / a) + b) / 12.0f;
    const float3 s = select(hi, lo, e <= 0.5f);
    const float ys = dot(s, float3(0.2627f, 0.6780f, 0.0593f));
    return 1000.0f * s * pow(max(ys, 1e-6f), 0.2f);
}

inline float3 nitsToLinear709(float3 nits) {
    float3 rgb = float3(dot(nits, float3( 1.6605f, -0.5876f, -0.0728f)),
                        dot(nits, float3(-0.1246f,  1.1329f, -0.0083f)),
                        dot(nits, float3(-0.0182f, -0.1006f,  1.1187f)));
    rgb = max(rgb, float3(0.0f)) / 203.0f;
    const float l = cuven::luma(rgb);
    if (l <= 1e-5f) { return float3(0.0f); }
    const float k = 0.75f;
    const float t = l <= k ? l : k + (1.0f - k) * (1.0f - exp(-(l - k) / (1.0f - k)));
    return saturate(rgb * (t / l));
}

inline float3 srgbEncode(float3 c) {
    const float3 x = max(c, float3(0.0f));
    return select(1.055f * pow(x, float3(1.0f / 2.4f)) - 0.055f, 12.92f * x, x <= 0.0031308f);
}

inline float3 srgbDecode(float3 c) {
    const float3 x = saturate(c);
    return select(pow((x + 0.055f) / 1.055f, float3(2.4f)), x / 12.92f, x <= 0.04045f);
}

inline float3 decodeHDR(float y, float2 c, uint kind, float3 fix, float valueScale) {
    // Video range, 10-bit codes in 16-bit containers (read as unorm; valueScale = 64 when the bits sit low)
    const float Y = (y * valueScale - 64.0f / 1023.0f) * (1023.0f / 876.0f);
    float Cb = (c.x * valueScale - 512.0f / 1023.0f) * (1023.0f / 896.0f);
    float Cr = (c.y * valueScale - 512.0f / 1023.0f) * (1023.0f / 896.0f);
    float3 nits;
    if (kind == 2u) {
        // The chroma fix the calibration fitted against the system's own decode (Dolby Vision 5's reshaping, roughly)
        Cb = Cb * fix.z + fix.x;
        Cr = Cr * fix.z + fix.y;
        const float3 lmsP = float3(Y + 0.0975689f * Cb + 0.205226f * Cr,
                                   Y - 0.1138760f * Cb + 0.133217f * Cr,
                                   Y + 0.0326151f * Cb - 0.676887f * Cr);
        const float3 lms = pqToNits(saturate(lmsP));
        nits = float3(dot(lms, float3( 3.06441879f, -2.16597676f,  0.10155818f)),
                      dot(lms, float3(-0.65612108f,  1.78554118f, -0.12943749f)),
                      dot(lms, float3( 0.01736321f, -0.04725154f,  1.03004253f)));
    } else {
        const float3 rgbP = saturate(float3(Y + 1.4746f * Cr, Y - 0.16455f * Cb - 0.57135f * Cr, Y + 1.8814f * Cb));
        nits = kind == 1u ? hlgToNits(rgbP) : pqToNits(rgbP);
    }
    return nitsToLinear709(max(nits, float3(0.0f)));
}

}

kernel void cuven_sampleVideoHDR(texture2d<float, access::sample> luma [[texture(0)]],
                                 texture2d<float, access::sample> chroma [[texture(1)]],
                                 texture2d<float, access::write> lightmap [[texture(2)]],
                                 constant float4 *params [[buffer(0)]],
                                 uint2 gid [[thread_position_in_grid]])
{
    // params[0…2]: the colour transform learned against the system's own decode (rows · (sRGB, 1));
    // params[3]: x = how to read the frame, y = where the 10 bits sit (1 high, 64 low);
    // params[4]: Dolby Vision 5's chroma fix (P offset, T offset, scale)
    const uint kind = uint(params[3].x + 0.5f);
    const float valueScale = params[3].y;
    const float3 fix = params[4].xyz;
    const uint w = lightmap.get_width();
    const uint h = lightmap.get_height();
    if (gid.x >= w || gid.y >= h) { return; }

    constexpr sampler linearClamp(coord::normalized, address::clamp_to_edge, filter::linear);
    const float2 cell = 1.0f / float2(float(w), float(h));
    const float2 origin = float2(gid) * cell;

    float3 sum = float3(0.0f);
    float weightSum = 0.0f;
    float peak = 0.0f;
    for (int j = 0; j < 6; ++j) {
        for (int i = 0; i < 6; ++i) {
            const float2 uv = origin + (float2(float(i), float(j)) + 0.5f) / 6.0f * cell;
            const float y = luma.sample(linearClamp, uv, level(0.0f)).r;
            const float2 cc = chroma.sample(linearClamp, uv, level(0.0f)).rg;
            const float3 e = srgbEncode(decodeHDR(y, cc, kind, fix, valueScale));
            const float3 c = srgbDecode(float3(dot(params[0].xyz, e) + params[0].w,
                                               dot(params[1].xyz, e) + params[1].w,
                                               dot(params[2].xyz, e) + params[2].w));
            const float l = cuven::luma(c);
            const float weight = 1.0f + 6.0f * smoothstep(0.2f, 0.85f, l);
            sum += c * weight;
            weightSum += weight;
            peak = max(peak, l);
        }
    }
    lightmap.write(float4(sum / weightSum, peak), gid);
}
