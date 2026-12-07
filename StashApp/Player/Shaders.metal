#include <metal_stdlib>
using namespace metal;

// The player's Metal passes. Without the beauty filter: `video_fragment` draws the frame.
// With it (stage 1: face smoothing and whitening, ported from the PC version's video_test.py):
//   beauty_prep   frame -> half size: I and I*I
//   beauty_blur   box filter, across then down (twice: for the means, then for the coefficients)
//   beauty_coeff  guided-filter coefficients a, b (fast guided filter, He & Sun 2015)
//   beauty_final  smoothed = a*I + b, mixed in by the masks; whitening; the finishing layers
//                 (enhance.py); all of it read through the reshape field; drawn letterboxed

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

// ---- the finishing layers' own small passes (quarter size, over the faces' rectangle)
//   enhance_prep    frame -> quarter size: the colour, and how much face skin is there
//   enhance_blur_h  wide blur across of (colour x skin, skin) and of the skin's highlights
//   (beauty_blur then blurs both down)

fragment float4 enhance_prep(VideoVertex in [[stage_in]],
                             texture2d<float> frame [[texture(0)]],
                             texture2d<float> masks [[texture(1)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 t = float2(1.0 / frame.get_width(), 1.0 / frame.get_height());
    // four samples, each the average of 2 x 2 pixels: the 4 x 4 block this quarter-size pixel covers
    float3 c = frame.sample(s, in.uv + t * float2(-1, -1)).rgb + frame.sample(s, in.uv + t * float2(1, -1)).rgb
             + frame.sample(s, in.uv + t * float2(-1, 1)).rgb + frame.sample(s, in.uv + t * float2(1, 1)).rgb;
    float4 m = masks.sample(s, in.uv);
    float skin = clamp(m.r / max(1.0 - m.a, 0.05), 0.0, 1.0);
    return float4(c * 0.25, skin);
}

struct WideBlurParams {
    float2 step;
    int radius;
    float level;      // the face's average brightness: what is brighter counts as highlight
};

fragment Pair enhance_blur_h(VideoVertex in [[stage_in]],
                             texture2d<float> quarter [[texture(0)]],
                             constant WideBlurParams &p [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float4 a = float4(0), b = float4(0);
    for (int i = -p.radius; i <= p.radius; i++) {
        float4 q = quarter.sample(s, in.uv + p.step * float(i));
        a += float4(q.rgb * q.a, q.a);
        float Y = dot(q.rgb, float3(0.299, 0.587, 0.114));
        b += float4(max(Y - p.level, 0.0) * q.a, 0, 0, 1);
    }
    float n = float(2 * p.radius + 1);
    Pair out;
    out.first = a / n;
    out.second = b / n;
    return out;
}

// ---- the last pass: everything put together and drawn

struct FinalParams {
    float4 smooth;    // strength, share of detail kept on the face, the same on the body, luma gamma (1 = no whitening)
    float4 flags;     // rosy, reshape field there, region masks there, face colour known
    float4 face;      // the face skin's average Cr, Cb (centred on 0), unused, distance between the eyes in pixels
    float4 size;      // one pixel in texture coordinates (x, y), sharpening radius in pixels, finishing layers on
    float4 layersA;   // colour grade, sharpen, dark circles, smile lines
    float4 layersB;   // lips, blush, contour, eye brightening
    float4 layersC;   // teeth, unused
};

static inline float3 ycc(float3 c) {
    float Y = dot(c, float3(0.299, 0.587, 0.114));
    return float3(Y, (c.r - Y) * 0.713, (c.b - Y) * 0.564);
}

static inline float3 shifted(float3 c, float dY, float dCr, float dCb) {
    return c + float3(dY + 1.403 * dCr, dY - 0.714 * dCr - 0.344 * dCb, dY + 1.773 * dCb);
}

static inline float luma(float3 c) { return dot(c, float3(0.299, 0.587, 0.114)); }

fragment float4 beauty_final(VideoVertex in [[stage_in]],
                             texture2d<float> frame [[texture(0)]],
                             texture2d<float> coeffA [[texture(1)]],
                             texture2d<float> coeffB [[texture(2)]],
                             texture2d<float> masks [[texture(3)]],
                             texture2d<float> field [[texture(4)]],
                             texture2d<float> regionA [[texture(5)]],
                             texture2d<float> regionB [[texture(6)]],
                             texture2d<float> quarter [[texture(7)]],
                             texture2d<float> wide [[texture(8)]],
                             texture2d<float> glow [[texture(9)]],
                             constant FinalParams &p [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    // Reshape: this pixel shows what the filtered picture has a little way off (the field says
    // where). Everything below is worked out at that place, which is the same as filtering
    // first and moving the pixels afterwards.
    float2 uv = in.uv;
    if (p.flags.y > 0.5) uv += field.sample(s, in.uv).rg;
    float3 I = frame.sample(s, uv).rgb;
    // r: smooth here (face skin without brows, eyes, lips, hair), g: smooth here (body skin),
    // b: skin of any kind (whiten here), a: features (brows, eyes, lips, hair)
    float4 mask = masks.sample(s, uv);
    float amount = p.smooth.x, gamma = p.smooth.w;

    // the smoothing passes only run over the masks' rectangle: outside it the coefficient
    // textures hold nothing meaningful, and the masks are zero there
    float3 out = I;
    if (mask.r + mask.g > 0.001) {
        float3 smooth = coeffA.sample(s, uv).rgb * I + coeffB.sample(s, uv).rgb;
        float3 detail = I - smooth;
        out = I + (smooth + p.smooth.z * detail - I) * (mask.g * amount);
        out = out + (smooth + p.smooth.y * detail - out) * (mask.r * amount);
    }

    if (gamma < 0.999) {
        // lift the luma by a gamma and scale the colour with it, so the skin keeps its hue
        float Y = max(luma(out), 1e-4);
        float ratio = clamp(pow(Y, gamma) / Y, 1.0, 1.6);
        float lift = clamp((1 - gamma) * 4, 0.0, 1.0);
        float rosy = p.flags.x;
        float3 tint = float3(1 + 0.035 * rosy * lift, 1 - 0.01 * rosy * lift, 1 - 0.02 * rosy * lift);
        float3 white = out * ratio * tint;
        out = clamp(out + (white - out) * mask.b, 0.0, 1.0);
    }

    if (p.size.w > 0.5) {
        float skin = mask.b, feat = mask.a;
        float faceSkin = clamp(mask.r / max(1.0 - mask.a, 0.05), 0.0, 1.0);
        float2 t = p.size.xy;
        float d = p.face.w;

        // colour grade: even the skin's blotchy colour towards the face's average, a little pinker, less yellow
        if (p.flags.w > 0.5 && p.layersA.x > 0 && skin > 0.002) {
            float3 c = ycc(out);
            float a = p.layersA.x * skin;
            out = shifted(out, 0, a * (0.30 * (p.face.x - c.y) + 0.010), a * (0.30 * (p.face.y - c.z) + 0.006));
        }

        if (p.flags.z > 0.5) {
            float4 ra = regionA.sample(s, uv);    // under-eye, folds, lips, inside of the mouth
            float4 rb = regionB.sample(s, uv);    // open eyes, blush, highlight, shade
            if (ra.r + ra.g + ra.b + ra.a + rb.r + rb.g + rb.b + rb.a + faceSkin > 0.002) {
                // dark circles and smile lines: lift the shadow towards the skin around it
                // (broad differences only, so the texture stays)
                float lift = ra.r * p.layersA.z * 0.85 + ra.g * p.layersA.w * 0.75;
                if (lift > 0.002) {
                    float4 w = wide.sample(s, uv);
                    float3 around = w.rgb / (w.a + 1e-3);
                    float2 o = t * (0.03 * d);
                    float3 here = (2.0 * quarter.sample(s, uv).rgb
                        + quarter.sample(s, uv + o).rgb + quarter.sample(s, uv - o).rgb
                        + quarter.sample(s, uv + float2(o.x, -o.y)).rgb + quarter.sample(s, uv + float2(-o.x, o.y)).rgb) / 6.0;
                    float3 delta = around - here;
                    float darker = clamp(luma(delta) / 0.012, 0.0, 1.0);
                    out += delta * lift * darker * faceSkin;
                }
                float3 c = ycc(out);
                float dY = 0, dCr = 0, dCb = 0;
                if (p.flags.w > 0.5) dY += skin * p.layersA.x * 0.35 * glow.sample(s, uv).r;     // soft glow on the highlights
                // A mask that is a moment behind a moving face lies partly over skin. Lips are
                // redder than the face's skin and teeth much less red, so each layer is held to
                // pixels of its own kind: no lipstick trail and no blue-grey patch on the skin.
                float skinCr = p.flags.w > 0.5 ? max(p.face.x, 0.02) : 0.06;
                float a = p.layersB.x * ra.b * (0.4 + 0.6 * smoothstep(0.8 * skinCr, 1.2 * skinCr, c.y));   // lip tint
                dCr += a * (0.045 + 0.35 * max(c.y, 0.0));
                dCb += a * -0.006;
                dY += a * (-0.04 * c.x);
                a = p.layersB.y * rb.g * faceSkin;                                              // blush
                dCr += a * 0.030;
                dCb += a * -0.004;
                dY += a * -0.008;
                a = p.layersB.z * faceSkin;                                                     // contour
                dY += a * (0.050 * rb.b - 0.040 * rb.a);
                dCr += a * 0.004 * rb.a;
                if (rb.r > 0.002) {                                                             // brighter eyes: local contrast
                    float2 o = t * (0.07 * d);
                    float around = (luma(quarter.sample(s, uv + float2(o.x, 0)).rgb) + luma(quarter.sample(s, uv - float2(o.x, 0)).rgb)
                        + luma(quarter.sample(s, uv + float2(0, o.y)).rgb) + luma(quarter.sample(s, uv - float2(0, o.y)).rgb)
                        + luma(quarter.sample(s, uv + 0.7 * o).rgb) + luma(quarter.sample(s, uv - 0.7 * o).rgb)
                        + luma(quarter.sample(s, uv + 0.7 * float2(o.x, -o.y)).rgb) + luma(quarter.sample(s, uv + 0.7 * float2(-o.x, o.y)).rgb)
                        + 2.0 * luma(quarter.sample(s, uv).rgb)) / 10.0;
                    dY += p.layersB.w * rb.r * (0.45 * (luma(I) - around) + 0.025);
                }
                a = p.layersC.x * ra.a * clamp((c.x - 0.30) / 0.15, 0.0, 1.0)                   // teeth
                    * (1.0 - smoothstep(0.45 * skinCr, 0.85 * skinCr, c.y));
                dCb += a * 0.7 * max(-c.z, 0.0);
                dCr += a * 0.4 * -max(c.y, 0.0);
                dY += a * 0.06;
                out = shifted(out, dY, dCr, dCb);
                feat = min(1.0, max(feat, rb.r + 0.6 * ra.b));
            }
        }

        // sharpening: features in full, skin not at all, everything else a little
        if (p.layersA.y > 0) {
            float2 o = t * p.size.z;
            float Y = luma(I);
            float blurred = 0.2 * Y + 0.2 * (luma(frame.sample(s, uv + o).rgb) + luma(frame.sample(s, uv - o).rgb)
                + luma(frame.sample(s, uv + float2(o.x, -o.y)).rgb) + luma(frame.sample(s, uv + float2(-o.x, o.y)).rgb));
            float detail = Y - blurred;
            // leave grain and compression noise alone
            detail = clamp(detail * clamp((abs(detail) - 0.004) / 0.008, 0.0, 1.0), -0.06, 0.06);
            out += detail * (p.layersA.y * (1.3 * feat + 0.35 * (1 - skin) * (1 - feat)));
        }
    }
    return float4(clamp(out, 0.0, 1.0), 1);
}
