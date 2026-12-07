#include <metal_stdlib>
using namespace metal;

// The player's Metal passes. Without the beauty filter: `video_fragment` draws the frame.
// With it (stage 1: face smoothing and whitening, ported from the PC version's video_test.py):
//   beauty_prep   frame -> half size: I and I*I
//   beauty_blur   box filter, across then down (twice: for the means, then for the coefficients)
//   beauty_coeff  guided-filter coefficients a, b (fast guided filter, He & Sun 2015)
//   beauty_final  smoothed = a*I + b, mixed in by the face mask; then whitening; drawn letterboxed

struct VideoVertex {
    float4 position [[position]];
    float2 uv;
};

vertex VideoVertex video_vertex(uint vid [[vertex_id]], constant float2 &scale [[buffer(0)]]) {
    const float2 corners[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
    float2 p = corners[vid];
    VideoVertex out;
    out.position = float4(p * scale, 0, 1);
    out.uv = float2((p.x + 1) * 0.5, (1 - p.y) * 0.5);
    return out;
}

fragment float4 video_fragment(VideoVertex in [[stage_in]], texture2d<float> frame [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return float4(frame.sample(s, in.uv).rgb, 1);
}

struct Pair {
    float4 first [[color(0)]];
    float4 second [[color(1)]];
};

fragment Pair beauty_prep(VideoVertex in [[stage_in]], texture2d<float> frame [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float3 c = frame.sample(s, in.uv).rgb;
    Pair out;
    out.first = float4(c, 1);
    out.second = float4(c * c, 1);
    return out;
}

struct BlurParams {
    float2 step;      // one texel along the blur direction
    int radius;
    int unused;
};

fragment Pair beauty_blur(VideoVertex in [[stage_in]],
                          texture2d<float> first [[texture(0)]],
                          texture2d<float> second [[texture(1)]],
                          constant BlurParams &p [[buffer(0)]]) {
    // A box filter with half the texture reads: a linear sample halfway between two texels is
    // their average, so the texels go in pairs (the centre, and an odd one at each end, alone).
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float4 a = first.sample(s, in.uv), b = second.sample(s, in.uv);
    int i = 1;
    for (; i + 1 <= p.radius; i += 2) {
        float2 o = p.step * (float(i) + 0.5);
        a += 2.0 * (first.sample(s, in.uv + o) + first.sample(s, in.uv - o));
        b += 2.0 * (second.sample(s, in.uv + o) + second.sample(s, in.uv - o));
    }
    if (i <= p.radius) {
        float2 o = p.step * float(i);
        a += first.sample(s, in.uv + o) + first.sample(s, in.uv - o);
        b += second.sample(s, in.uv + o) + second.sample(s, in.uv - o);
    }
    float n = float(2 * p.radius + 1);
    Pair out;
    out.first = a / n;
    out.second = b / n;
    return out;
}

fragment Pair beauty_coeff(VideoVertex in [[stage_in]],
                           texture2d<float> mean [[texture(0)]],
                           texture2d<float> meanOfSquares [[texture(1)]],
                           constant float &eps [[buffer(0)]]) {
    constexpr sampler s(filter::nearest, address::clamp_to_edge);
    float3 m = mean.sample(s, in.uv).rgb;
    float3 v = max(meanOfSquares.sample(s, in.uv).rgb - m * m, float3(0));
    float3 a = v / (v + eps);
    Pair out;
    out.first = float4(a, 1);
    out.second = float4(m - a * m, 1);
    return out;
}

struct FinalParams {
    float amount;     // smoothing strength (0.55)
    float keep;       // share of the detail put back (0.35)
    float gamma;      // luma gamma for whitening, 1 = none
    float rosy;
    float warp;       // 1: the reshape field is there
    float unused0;
    float unused1;
    float unused2;
};

fragment float4 beauty_final(VideoVertex in [[stage_in]],
                             texture2d<float> frame [[texture(0)]],
                             texture2d<float> coeffA [[texture(1)]],
                             texture2d<float> coeffB [[texture(2)]],
                             texture2d<float> masks [[texture(3)]],
                             texture2d<float> field [[texture(4)]],
                             constant FinalParams &p [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    // Reshape: this pixel shows what the filtered picture has a little way off (the field says
    // where). Everything below is worked out at that place, which is the same as filtering
    // first and moving the pixels afterwards.
    float2 uv = in.uv;
    if (p.warp > 0.5) uv += field.sample(s, in.uv).rg;
    float3 I = frame.sample(s, uv).rgb;
    float2 mask = masks.sample(s, uv).rg;      // r: smooth here, g: whiten here

    // the smoothing passes only run over the faces' rectangle: outside it the coefficient
    // textures hold nothing meaningful, and the mask is zero there
    float3 out = I;
    if (mask.r > 0.001) {
        float3 smooth = coeffA.sample(s, uv).rgb * I + coeffB.sample(s, uv).rgb;
        smooth += p.keep * (I - smooth);
        out = I + (smooth - I) * (mask.r * p.amount);
    }

    if (p.gamma < 0.999) {
        // lift the luma by a gamma and scale the colour with it, so the skin keeps its hue
        float Y = max(dot(out, float3(0.299, 0.587, 0.114)), 1e-4);
        float ratio = clamp(pow(Y, p.gamma) / Y, 1.0, 1.6);
        float lift = clamp((1 - p.gamma) * 4, 0.0, 1.0);
        float3 tint = float3(1 + 0.035 * p.rosy * lift, 1 - 0.01 * p.rosy * lift, 1 - 0.02 * p.rosy * lift);
        float3 white = out * ratio * tint;
        out = clamp(out + (white - out) * mask.g, 0.0, 1.0);
    }
    return float4(out, 1);
}
