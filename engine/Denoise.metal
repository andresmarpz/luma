#include <metal_stdlib>
using namespace metal;

float luma(float3 c) { return dot(c, float3(.2126, .7152, .0722)); }

kernel void denoise(texture2d<float, access::read> current [[texture(0)]],
                    texture2d<float, access::read> previous [[texture(1)]],
                    texture2d<float, access::write> out [[texture(2)]],
                    constant float *p [[buffer(0)]], uint2 xy [[thread_position_in_grid]]) {
    int2 size = int2(current.get_width(), current.get_height());
    int2 at = int2(xy);
    if (at.x >= size.x || at.y >= size.y) return;
    float3 lo = float3(1.), hi = float3(0.), mean = float3(0.), before = float3(0.);
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            uint2 q = uint2(clamp(at + int2(x, y), int2(0), size - 1));
            float3 c = current.read(q).rgb;
            lo = min(lo, c);
            hi = max(hi, c);
            mean += c;
            before += previous.read(q).rgb;
        }
    }
    mean /= 9.;
    before /= 9.;
    float motion = abs(luma(mean) - luma(before));
    float w = p[0] * (1. - smoothstep(p[1], p[2], motion));
    float3 clamped = clamp(previous.read(uint2(at)).rgb, lo - .01, hi + .01);
    out.write(float4(mix(current.read(uint2(at)).rgb, clamped, w), 1.), xy);
}
