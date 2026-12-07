#include <metal_stdlib>
using namespace metal;

// HDR video (10-bit YCbCr, BT.2020, PQ or HLG) -> ordinary video (8-bit RGB, BT.709) for an
// ordinary screen and for everything downstream that expects ordinary video.
//   1. YCbCr -> R'G'B' (BT.2020 non-constant luminance)
//   2. undo the transfer curve -> light in nits (PQ: absolute; HLG: for a 1000-nit display)
//   3. tone map: unchanged up to 60% of SDR white, then a smooth shoulder that brings the
//      highlights (up to 1000 nits) into what is left; applied to the largest channel so hue stays
//   4. BT.2020 -> BT.709 primaries, clip, gamma 2.2

struct EngineVertex {
    float4 position [[position]];
    float2 uv;
};

vertex EngineVertex engine_vertex(uint vid [[vertex_id]]) {
    const float2 corners[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
    float2 p = corners[vid];
    EngineVertex out;
    out.position = float4(p, 0, 1);
    out.uv = float2((p.x + 1) * 0.5, (1 - p.y) * 0.5);
    return out;
}

struct HDRParams {
    int mode;          // 1: PQ, 2: HLG
    int fullRange;     // 0: video range (64-940 / 64-960 of 1023), 1: full range
    float peak;        // brightest input the shoulder still tells apart, in nits (1000)
    float white;       // nits shown as SDR white (203, the HDR reference white)
};

static float3 pq_to_nits(float3 e) {
    const float m1 = 0.1593017578125, m2 = 78.84375;
    const float c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875;
    float3 p = pow(clamp(e, 0.0, 1.0), float3(1.0 / m2));
    return 10000.0 * pow(max(p - c1, 0.0) / (c2 - c3 * p), float3(1.0 / m1));
}

static float3 hlg_to_nits(float3 e) {
    const float a = 0.17883277, b = 0.28466892, c = 0.55991073;
    e = clamp(e, 0.0, 1.0);
    float3 low = e * e / 3.0;
    float3 high = (exp((e - c) / a) + b) / 12.0;
    float3 scene = select(high, low, e <= 0.5);
    float Y = dot(scene, float3(0.2627, 0.6780, 0.0593));
    return 1000.0 * scene * pow(max(Y, 1e-6), 0.2);        // the HLG system gamma of 1.2 at 1000 nits
}

fragment float4 hdr_to_sdr(EngineVertex in [[stage_in]],
                           texture2d<float> luma [[texture(0)]],
                           texture2d<float> chroma [[texture(1)]],
                           constant HDRParams &p [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    // the 10 bits sit at the top of 16: a sample reads as code * 64 / 65535, wanted is code / 1023
    const float scale = 65535.0 / 65472.0;
    float y = luma.sample(s, in.uv).r * scale;
    float2 c = chroma.sample(s, in.uv).rg * scale;
    if (p.fullRange == 0) {
        y = (y - 64.0 / 1023.0) * (1023.0 / 876.0);
        c = (c - 512.0 / 1023.0) * (1023.0 / 896.0);
    } else {
        c = c - 512.0 / 1023.0;
    }
    float3 rgb = float3(y + 1.4746 * c.y,
                        y - 0.16455 * c.x - 0.57135 * c.y,
                        y + 1.8814 * c.x);

    float3 nits = p.mode == 2 ? hlg_to_nits(rgb) : pq_to_nits(rgb);

    // in units of SDR white
    float3 x = nits / p.white;
    float top = max(p.peak / p.white, 1.5);
    const float knee = 0.6;
    float m = max(max(x.r, x.g), max(x.b, 1e-6));
    if (m > knee) {
        // t / (t + a) shoulder, scaled to reach 1 at the peak and to leave the knee at slope 1
        float a = (1.0 - knee) / (top - 1.0);
        float t = clamp((m - knee) / (top - knee), 0.0, 1.0);
        float mapped = knee + (1.0 - knee) * t * (1.0 + a) / (t + a);
        x *= mapped / m;
    }

    float3 out = float3(dot(x, float3(1.6605, -0.5876, -0.0728)),
                        dot(x, float3(-0.1246, 1.1329, -0.0083)),
                        dot(x, float3(-0.0182, -0.1006, 1.1187)));
    out = pow(clamp(out, 0.0, 1.0), float3(1.0 / 2.2));
    return float4(out, 1);
}

// The plain picture, letterboxed: what a project needs to show frames when it has no passes of
// its own (used by the kit's EngineVideoView; see StashApp/Engine/README.md).

vertex EngineVertex engine_fit_vertex(uint vid [[vertex_id]], constant float2 &scale [[buffer(0)]]) {
    const float2 corners[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
    float2 p = corners[vid];
    EngineVertex out;
    out.position = float4(p * scale, 0, 1);
    out.uv = float2((p.x + 1) * 0.5, (1 - p.y) * 0.5);
    return out;
}

fragment float4 engine_frame(EngineVertex in [[stage_in]], texture2d<float> frame [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return float4(frame.sample(s, in.uv).rgb, 1);
}
