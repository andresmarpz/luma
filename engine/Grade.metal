#include <metal_stdlib>
using namespace metal;

float luma(float3 c) { return dot(c, float3(.2126, .7152, .0722)); }
float3 decode(float3 c) {
    return select(c/12.92, pow((c+.055)/1.055, float3(2.4)), c>.04045);
}
float3 encode(float3 c) {
    return select(12.92*c, 1.055*pow(c, float3(1./2.4))-.055, c>.0031308);
}

kernel void lightGather(texture2d<float, access::sample> src [[texture(0)]],
                        texture2d<float, access::sample> mask [[texture(1)]],
                        texture2d<float, access::write> dst [[texture(2)]],
                        uint2 xy [[thread_position_in_grid]]) {
    constexpr sampler sp(coord::pixel, address::clamp_to_edge, filter::nearest);
    constexpr sampler ms(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 inv = 1./float2(src.get_width(),src.get_height());
    float2 sum = float2(0.);
    uint2 base = xy*8;
    for (uint dy = 0; dy < 8; ++dy) {
        for (uint dx = 0; dx < 8; ++dx) {
            float2 at = float2(base+uint2(dx,dy))+.5;
            float3 c = src.sample(sp,at).rgb;
            // Read light from skin only. A black shirt, hair or beard is dark by color, not by shadow.
            float skin = smoothstep(.01,.07,c.r-c.g)*smoothstep(-.025,.03,c.g-c.b)*smoothstep(.1,.22,luma(c));
            float m = mask.sample(ms, at*inv).r*skin;
            sum += float2(luma(decode(c))*m, m);
        }
    }
    dst.write(float4(sum/64., 0., 0.), xy);
}

kernel void lightBlurH(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       uint2 xy [[thread_position_in_grid]]) {
    int limit = int(src.get_width())-1;
    float2 sum = float2(0.);
    float total = 0.;
    for (int i = -18; i <= 18; ++i) {
        float w = exp(-.5*float(i*i)/36.);
        int x = min(max(int(xy.x)+i, 0), limit);
        sum += src.read(uint2(x,xy.y)).rg*w;
        total += w;
    }
    dst.write(float4(sum/total, 0., 0.), xy);
}

kernel void lightBlurV(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       uint2 xy [[thread_position_in_grid]]) {
    int limit = int(src.get_height())-1;
    float2 sum = float2(0.);
    float total = 0.;
    for (int i = -18; i <= 18; ++i) {
        float w = exp(-.5*float(i*i)/36.);
        int y = min(max(int(xy.y)+i, 0), limit);
        sum += src.read(uint2(xy.x,y)).rg*w;
        total += w;
    }
    dst.write(float4(sum/total, 0., 0.), xy);
}

kernel void grade(texture2d<float, access::sample> src [[texture(0)]],
                  texture2d<float, access::write> dst [[texture(1)]],
                  texture2d<float, access::sample> mask [[texture(2)]],
                  texture2d<float, access::sample> light [[texture(3)]],
                  constant float *p [[buffer(0)]], uint2 xy [[thread_position_in_grid]]) {
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::nearest);
    constexpr sampler ls(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 at = float2(xy)+.5;
    float3 rgb = src.sample(s,at).rgb;
    float2 pos = (at/float2(src.get_width(),src.get_height()) - float2(p[2],p[3])) /
                 max(float2(p[4],p[5]), float2(.1));
    float faceWeight = exp(-1.7*dot(pos,pos));
    float local;
    if (p[16] > 0.) {
        float2 uv = at/float2(src.get_width(),src.get_height());
        float2 L = light.sample(ls,uv).rg;
        float illum = L.r/max(L.g,1e-3);
        float cover = L.g;
        float2 center = float2(p[2],p[3]);
        float2 step = float2(.22*p[4], .18*p[5]);
        const float2 offsets[5] = { float2(0.), float2(step.x,0.), float2(-step.x,0.),
                                    float2(0.,step.y), float2(0.,-step.y) };
        float ref = 0.;
        for (int i = 0; i < 5; ++i) {
            float2 q = light.sample(ls,center+offsets[i]).rg;
            ref += log2(max(q.r/max(q.g,1e-3),1e-4));
        }
        ref *= .2;
        float person = smoothstep(.2,.8,mask.sample(ls,uv).r);
        // Fill the face, ears and neck only, fading out by the shoulders.
        float region = exp(-.7*dot(pos,pos));
        local = clamp(-p[16]*(log2(max(illum,1e-4))-ref), -.6, .6)*person*region*smoothstep(.02,.15,cover);
    } else {
        local = -p[1]*tanh(pos.x*5.)*faceWeight;
    }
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
