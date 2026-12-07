#include <metal_stdlib>
using namespace metal;

// Draws the current video frame, letterboxed. This is where the beauty filter's passes will go:
// the frame is already a GPU texture here, so smoothing, whitening, colour and the reshape warp
// become extra fragment/compute passes between the decoder and the screen.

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
