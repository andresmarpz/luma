#include <metal_stdlib>
using namespace metal;

float luma(float3 c) { return dot(c, float3(.2126, .7152, .0722)); }
float3 decode(float3 c) {
    return select(c/12.92, pow((c+.055)/1.055, float3(2.4)), c>.04045);
}
float3 encode(float3 c) {
    return select(12.92*c, 1.055*pow(c, float3(1./2.4))-.055, c>.0031308);
}

kernel void grade(texture2d<float, access::sample> src [[texture(0)]],
                  texture2d<float, access::write> dst [[texture(1)]],
                  constant float *p [[buffer(0)]], uint2 xy [[thread_position_in_grid]]) {
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::nearest);
    float2 at = float2(xy)+.5;
    float3 rgb = src.sample(s,at).rgb;
    float2 pos = (at/float2(src.get_width(),src.get_height()) - float2(p[2],p[3])) /
                 max(float2(p[4],p[5]), float2(.1));
    float faceWeight = exp(-1.7*dot(pos,pos));
    float local = -p[1]*tanh(pos.x*5.)*faceWeight;
    // Avoid turning already clipped highlights gray when the window is very bright.
    local *= 1.-.72*smoothstep(.85,1.,luma(rgb));
    float3 gains = exp2(float3(p[6]+p[7]*.4 + p[17], -p[7]*.6, -p[6]+p[7]*.4 + p[18]));
    float3 c = decode(rgb)*gains*exp2(p[0]+local);
    // Roll the brightest channel off together with its neighbors to preserve hue.
    // Always do it on the face, so a window-lit cheek does not burn while exposure holds steady.
    float peak = max(max(c.r,c.g),c.b);
    float knee = .82;
    float protect = max(smoothstep(0.,.25,p[0]+local), faceWeight);
    if (peak > knee && protect > .001) {
        float mapped = knee+(1.-knee)*(1.-exp(-(peak-knee)/(1.-knee)));
        c *= mix(1.,mapped/peak,protect);
    }
    c = encode(c);
    float y = luma(c);
    float t = y + p[8]*(y-.45)*1.4;
    t += p[9]*smoothstep(.48,1.,y)*.42 + p[10]*y*3.*(1.-smoothstep(.1,.65,y))*(1.-.75*faceWeight);
    // Shadow lift fills the room but keeps the face's natural modeling.
    t += p[11]*(1.-smoothstep(.08,.52,y));
    if (p[14] > 0.) {
        float3 blur = (src.sample(s,at,int2(1,0)).rgb+src.sample(s,at,int2(-1,0)).rgb+
                       src.sample(s,at,int2(0,1)).rgb+src.sample(s,at,int2(0,-1)).rgb)*.25;
        t += clamp(luma(rgb-blur),-.08,.08)*p[14]*3.;
    }
    float3 chroma = c-y;
    float range = max(max(c.r,c.g),c.b)-min(min(c.r,c.g),c.b);
    float skin = smoothstep(.01,.07,c.r-c.g)*smoothstep(-.025,.03,c.g-c.b);
    float boost = p[12]*(1.-smoothstep(.05,.55,range))*(1.-.68*skin);
    chroma *= max(0.,1.+p[13]+boost);
    if (p[15] > 0.) {
        // Rotate skin hue from red toward yellow, up to 8 degrees, and calm its saturation slightly.
        float a = p[15]*skin*.14;
        float3 k = float3(.57735);
        chroma = chroma*cos(a) + cross(k,chroma)*sin(a) + k*dot(k,chroma)*(1.-cos(a));
        chroma *= 1.-p[15]*skin*.12;
    }
    t = saturate(t);
    float fit = min((1.-t)/max(.0001,max(max(chroma.r,chroma.g),chroma.b)),
                    t/max(.0001,-min(min(chroma.r,chroma.g),chroma.b)));
    dst.write(float4(t+chroma*min(1.,fit),1.),xy);
}
