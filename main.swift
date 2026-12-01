// CRT — retro display effects for your whole Mac.
// Screen is captured with ScreenCaptureKit and re-rendered through Metal shaders
// in a click-through overlay. Controlled from a Liquid Glass "Remote" that drops
// out of the notch (or click the Dock icon).
//
// Remote gestures: swipe = change channel · twist = tuning knob · pinch = intensity
//                  · press hard (Force Touch) = degauss
// Hotkeys (⌃⌥⌘): C power · M next channel · W TV wall · S screensaver · R remote · Q emergency quit

import Cocoa
import SwiftUI
import MetalKit
import ScreenCaptureKit
import Carbon.HIToolbox
import IOKit.ps

// MARK: - Shaders

let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VOut { float4 pos [[position]]; float2 uv; };

vertex VOut vmain(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    VOut o;
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv  = float2(p.x, 1.0 - p.y);
    return o;
}

// Per-channel look
struct P { float curve; float scan; float mask; float bloom; float lineSize; float aberr;
           float vignette; float noise; float bright; float p0; float p1; float p2; };

struct U {
    float2 res; float time; float audio;
    float2 mouse; float2 logoPos;
    float2 logoSize; float saver; float flash;
    float4 logoColor;
    float staticAmt; float degauss; float powerX; float powerY;
    float powerGlow; float osdAlpha; float wall; int mode;
    float aspect; int hover; float decay; float pad;
};

constexpr sampler S(filter::linear, address::clamp_to_edge);

float hash(float2 p) { return fract(sin(dot(p, float2(12.9898, 78.233))) * 43758.5453); }
float luma(float3 c) { return dot(c, float3(0.299, 0.587, 0.114)); }

#define ARGS texture2d<float> tex, texture2d<float> logo, constant U& u
#define PASS tex, logo, u

// Screen source, with the bouncing screensaver logo composited in.
float3 src(ARGS, float2 uv) {
    float3 c = tex.sample(S, uv).rgb;
    if (u.saver > 0.0) {
        float2 l = (uv - u.logoPos) / u.logoSize + 0.5;
        float a = 0.0;
        if (l.x >= 0.0 && l.x <= 1.0 && l.y >= 0.0 && l.y <= 1.0) a = logo.sample(S, l).a;
        float3 sc = u.logoColor.rgb * a * (1.0 + u.flash * 1.5) + u.flash * 0.08;
        c = mix(c, sc, u.saver);
    }
    return c;
}
#define SRC(p) src(PASS, (p))

float3 glow8(ARGS, float2 uv, float r, float2 res) {
    float3 g = 0.0;
    for (int i = 0; i < 8; i++) {
        float a = float(i) * 0.7853982;
        g += SRC(uv + float2(cos(a), sin(a)) * r / res);
    }
    return g / 8.0;
}

float sobel(ARGS, float2 uv, float r, float2 res) {
    float2 d = r / res;
    float tl = luma(SRC(uv + float2(-d.x, -d.y))), t = luma(SRC(uv + float2(0, -d.y))), tr = luma(SRC(uv + float2(d.x, -d.y)));
    float l  = luma(SRC(uv + float2(-d.x, 0))),                                         rr = luma(SRC(uv + float2(d.x, 0)));
    float bl = luma(SRC(uv + float2(-d.x, d.y))),  b = luma(SRC(uv + float2(0, d.y))),  br = luma(SRC(uv + float2(d.x, d.y)));
    float gx = (tr + 2.0 * rr + br) - (tl + 2.0 * l + bl);
    float gy = (bl + 2.0 * b + br) - (tl + 2.0 * t + tr);
    return length(float2(gx, gy));
}

float glyph(int n, float2 p) {
    p = floor(p * float2(-4.0, 4.0) + 2.5);
    if (clamp(p.x, 0.0, 4.0) == p.x && clamp(p.y, 0.0, 4.0) == p.y) {
        int a = int(round(p.x) + 5.0 * round(p.y));
        if (((n >> a) & 1) == 1) return 1.0;
    }
    return 0.0;
}

float3 heat(float x) {
    const float3 p[7] = { float3(0.0, 0.0, 0.05), float3(0.15, 0.0, 0.45), float3(0.6, 0.0, 0.6),
                          float3(0.95, 0.15, 0.1), float3(1.0, 0.6, 0.0), float3(1.0, 0.95, 0.4), float3(1.0) };
    x = saturate(x) * 6.0;
    int i = min(int(x), 5);
    return mix(p[i], p[i + 1], x - float(i));
}

// One channel's picture
float3 shade(ARGS, int mode, float2 uv, float2 c, float2 pos, float2 res, constant P& p) {
    float t = u.time;
    float2 px = 1.0 / res;
    float bloom = max(p.bloom, u.audio * 0.25) * (1.0 + u.audio * 4.0);
    float3 col;

    if (mode == 0 || mode == 1 || mode == 2 || mode == 10) {
        float ab = p.aberr * px.x * (0.4 + 0.6 * length(c));
        col = float3(SRC(uv + float2(ab, 0)).r, SRC(uv).g, SRC(uv - float2(ab, 0)).b);
        if (bloom > 0.0) { float3 g = glow8(PASS, uv, p.lineSize * 1.6, res); col += g * g * bloom; }
        if (mode == 1 || mode == 2) {
            float3 tint = mode == 1 ? float3(0.25, 1.0, 0.4) : float3(1.0, 0.62, 0.12);
            col = tint * (pow(luma(col), 0.85) * 1.2 + 0.025);
        } else if (mode == 10) {
            float2 d = (uv - u.mouse) * float2(u.aspect, 1.0);
            float spot = smoothstep(0.24, 0.03, length(d));
            col *= (0.03 + spot * 1.2) * mix(float3(1.0), float3(1.06, 0.96, 0.8), spot);
        }
    } else if (mode == 3) {                                       // VHS
        float2 v = uv;
        float band = exp(-pow((v.y - fract(t * 0.11)) * 30.0, 2.0));
        v.x += sin(v.y * 12.0 + t * 1.3) * 0.0006 + sin(v.y * 90.0 + t * 7.0) * 0.00025;
        v.x += band * (hash(float2(floor(v.y * res.y / 3.0), floor(t * 30.0))) - 0.5) * 0.02;
        float gl = step(0.95, hash(float2(floor(t * 3.0), 7.0)));
        v.x += gl * step(abs(v.y - hash(float2(floor(t * 3.0), 3.0))), 0.025) * 0.03;
        float3 rgb = SRC(v);
        float3 cs = 0.0;
        for (int k = 0; k < 7; k++) cs += SRC(v + float2((float(k) * 2.5 - 11.0) * px.x, 0));
        cs /= 7.0;
        col = luma(rgb) + (cs - luma(cs)) * 1.15;
        col *= float3(1.05, 1.0, 0.9);
        col += band * (hash(pos + t) - 0.5) * 0.35 + 0.02;
    } else if (mode == 4) {                                       // Neon edges
        float e  = sobel(PASS, uv, 1.5, res);
        float ew = sobel(PASS, uv, 5.0, res);
        float3 base = SRC(uv);
        float3 hue = 0.5 + 0.5 * cos(6.2831 * (uv.x * 0.6 + uv.y * 0.4 - t * 0.08 + float3(0.0, 0.33, 0.67)));
        float3 tint = mix(hue, base / max(max(base.r, max(base.g, base.b)), 0.05), 0.35);
        col = tint * (smoothstep(0.06, 0.4, e) * 1.6 + smoothstep(0.03, 0.6, ew) * 0.55 * (1.0 + u.audio * 2.0)) + base * 0.05;
    } else if (mode == 5) {                                       // ASCII
        float cs = 8.0 * max(1.0, floor(p.lineSize / 3.0));       // 8 px cells = 1 px per glyph dot (crisp)
        float2 cell = floor(uv * res / cs);
        float3 cc = SRC((cell + 0.5) * cs / res);
        float g = luma(cc);
        int n = 0;
        if (g > 0.08) n = 4096;
        if (g > 0.2) n = 65600;
        if (g > 0.3) n = 332772;
        if (g > 0.4) n = 15255086;
        if (g > 0.5) n = 23385164;
        if (g > 0.6) n = 15252014;
        if (g > 0.7) n = 13199452;
        if (g > 0.8) n = 11512810;
        float2 q = fract(uv * res / cs) * 2.0 - 1.0; q.y = -q.y;
        col = glyph(n, q) * (cc * 1.35 + 0.06) + SRC(uv) * 0.22;  // faint underlay keeps text legible
    } else if (mode == 6) {                                       // Night vision
        float3 b = SRC(uv) + glow8(PASS, uv, p.lineSize * 2.0, res) * 0.4;
        float l = pow(luma(b), 0.7) * 1.5 + 0.06;
        l += (hash(floor(pos * 0.5) + floor(t * 24.0)) - 0.5) * 0.25;
        col = float3(0.3, 1.0, 0.35) * l;
        float2 d = (uv - 0.5) * float2(res.x / res.y, 1.0);
        col *= smoothstep(0.5, 0.46, length(d));
    } else if (mode == 7) {                                       // Thermal
        float3 b = SRC(uv) * 0.5 + glow8(PASS, uv, p.lineSize * 1.5, res) * 0.5;
        col = heat(luma(b) * 1.1 + 0.03);
    } else if (mode == 8) {                                       // Handheld LCD
        float cs = max(p.lineSize * 1.5, 4.0);
        float2 cell = floor(pos / cs);
        float g = luma(SRC((cell + 0.5) * cs / res));
        const float bayer[16] = { 0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5 };
        int2 b = int2(cell) & 3;
        float d = bayer[b.y * 4 + b.x] / 16.0 - 0.47;
        int lv = clamp(int(floor(g * 4.0 + d)), 0, 3);
        const float3 pal[4] = { float3(0.06, 0.2, 0.06), float3(0.19, 0.38, 0.19), float3(0.55, 0.67, 0.06), float3(0.65, 0.78, 0.1) };
        col = pal[lv];
        float2 f = fract(pos / cs);
        col *= (f.x < 0.85 && f.y < 0.85) ? 1.0 : 0.82;
    } else if (mode == 9) {                                       // Hologram
        float2 h = uv;
        float jit = step(0.9, hash(float2(floor(t * 12.0), 1.0)));
        h.x += jit * (hash(float2(floor(t * 40.0), floor(h.y * 40.0))) - 0.5) * 0.01;
        float3 b = SRC(h);
        float e = sobel(PASS, h, 1.5, res);
        float3 tint = float3(0.25, 0.85, 1.0);
        col = tint * (pow(luma(b), 0.9) * 0.85 + smoothstep(0.05, 0.4, e) * 1.2);
        float bd = fract(h.y * 3.0 + t * 0.4);
        col += tint * 0.08 * smoothstep(0.0, 0.05, bd) * smoothstep(0.15, 0.05, bd);
        col *= 0.88 + 0.12 * hash(float2(floor(t * 15.0), 2.0));
        col.r += SRC(h + float2(p.aberr * px.x * 2.0, 0)).r * 0.15;
    } else {                                                      // 11: clean signal
        col = SRC(uv);
    }
    return col;
}

// Tube finish: scanlines, phosphor mask, vignette, flicker, grain, rounded corners
float3 finish(float3 col, float2 uv, float2 pos, float2 res, constant P& p, constant U& u) {
    float t = u.time;
    if (p.scan > 0.0) {
        float l = luma(col);
        float fy = fract(uv.y * res.y / p.lineSize) - 0.5;
        float w = mix(0.17, 0.45, saturate(l));
        col *= mix(1.0, exp(-(fy * fy) / (2.0 * w * w)), p.scan);
        col *= 1.0 - 0.012 * sin(t * 377.0);
        float rb = fract(uv.y - t * 0.07) - 0.5;
        col *= 1.0 + 0.035 * exp(-rb * rb * 150.0);
    }
    if (p.mask > 0.0) {
        int m = int(floor(pos.x * 3.0 / p.lineSize)) % 3;
        float lo = 1.0 - p.mask;
        col *= m == 0 ? float3(1, lo, lo) : (m == 1 ? float3(lo, 1, lo) : float3(lo, lo, 1));
    }
    col *= p.bright * (1.0 + u.audio * 0.5);
    if (p.vignette > 0.0) {
        float v = uv.x * uv.y * (1.0 - uv.x) * (1.0 - uv.y);
        col *= pow(saturate(16.0 * v), p.vignette);
    }
    col += (hash(pos + fract(t * 7.0) * 113.0) - 0.5) * p.noise;
    if (p.curve > 0.0) {
        float R = res.y * 0.025 + 2.0;
        float2 e = min(uv, 1.0 - uv) * res;
        float2 q = max(float2(R) - e, 0.0);
        col *= smoothstep(0.0, 3.0, R - length(q));
    }
    return col;
}

fragment float4 feffect(VOut in [[stage_in]],
                        texture2d<float> tex [[texture(0)]],
                        texture2d<float> logo [[texture(1)]],
                        texture2d<float> osd [[texture(2)]],
                        texture2d<float> labels [[texture(3)]],
                        constant U& u [[buffer(0)]],
                        constant float4* rip [[buffer(1)]],
                        constant P* params [[buffer(2)]]) {
    // Power on/off: the picture squeezes into a bright line, then a dot.
    float2 pc = in.uv * 2.0 - 1.0;
    if (abs(pc.y) > u.powerY || abs(pc.x) > u.powerX) return float4(0, 0, 0, 1);
    pc /= float2(u.powerX, u.powerY);
    float2 iuv = pc * 0.5 + 0.5;
    float3 phosphor = float3(0.45, 1.0, 0.55);
    float3 col;

    if (u.wall > 0.5) {
        // TV store wall: every channel at once, 4 x 3
        float2 g = iuv * float2(4.0, 3.0);
        int2 cell = int2(min(floor(g), float2(3.0, 2.0)));
        int idx = cell.y * 4 + cell.x;
        float2 l = g - float2(cell);
        float2 lm = float2((l.x - 0.03) / 0.94, (l.y - 0.04) / 0.84);
        bool hov = idx == u.hover;
        float2 cellRes = u.res / float2(4.0, 3.0) * float2(0.94, 0.84);
        if (lm.x < 0.0 || lm.x > 1.0 || lm.y < 0.0 || lm.y > 1.0) {
            col = float3(0.045, 0.047, 0.055);
            if (l.y > 0.88) {
                float a = labels.sample(S, float2(l.x, (float(idx) + (l.y - 0.88) / 0.12) / 12.0)).a;
                col = mix(col, hov ? phosphor : float3(0.55), a);
            } else if (hov) {
                col += phosphor * 0.22;
            }
        } else {
            constant P& pp = params[idx];
            float2 cc = lm * 2.0 - 1.0;
            cc *= 1.0 + max(pp.curve, 0.035) * float2(cc.y * cc.y, cc.x * cc.x);
            float2 uv = cc * 0.5 + 0.5;
            if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
                col = hov ? phosphor * 0.22 : float3(0.0);
            } else {
                float2 pos = uv * cellRes;
                col = finish(shade(PASS, idx, uv, cc, pos, cellRes, pp), uv, pos, cellRes, pp, u);
                if (!hov) col *= 0.8;
            }
        }
    } else {
        constant P& pp = params[u.mode];
        // No geometric warp here: the picture must stay aligned with the real
        // pointer. The tube look comes from rounded corners + vignette in finish().
        float2 c = iuv * 2.0 - 1.0;
        if (u.pad > 0.5) c *= 1.0 + pp.curve * float2(c.y * c.y, c.x * c.x);   // optional curved glass
        c += u.degauss * 0.02 * float2(sin(c.y * 9.0 + u.time * 25.0), sin(c.x * 7.0 + u.time * 21.0));
        float2 uv = c * 0.5 + 0.5;
        if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) return float4(0, 0, 0, 1);

        for (int i = 0; i < 8; i++) {                                // click ripples
            float4 r = rip[i];
            if (r.z < 0.0 || r.z > 1.6) continue;
            float2 d = uv - r.xy; d.x *= u.aspect;
            float dist = length(d);
            float k = exp(-pow((dist - r.z * 0.45) * 22.0, 2.0)) * (1.0 - r.z / 1.6);
            float2 dir = d / max(dist, 1e-4);
            uv -= float2(dir.x / u.aspect, dir.y) * k * 0.012;
        }

        col = shade(PASS, u.mode, uv, c, in.pos.xy, u.res, pp);

        if (u.osdAlpha > 0.0) {                                      // channel number, burned into the tube
            float2 o = (uv - float2(0.70, 0.05)) / float2(0.26, 0.1);
            if (o.x >= 0.0 && o.x <= 1.0 && o.y >= 0.0 && o.y <= 1.0) {
                float a = osd.sample(S, o).a;
                col = mix(col, phosphor * 1.3, a * u.osdAlpha);
            }
        }
        col = finish(col, uv, in.pos.xy, u.res, pp, u);

        if (u.degauss > 0.0) {                                       // degauss colour swirl
            float ang = u.degauss * 6.0 * sin(length(c) * 8.0 - u.time * 12.0);
            float3 yiq = float3(dot(col, float3(0.299, 0.587, 0.114)),
                                dot(col, float3(0.596, -0.274, -0.322)),
                                dot(col, float3(0.211, -0.523, 0.312)));
            float cs = cos(ang), sn = sin(ang);
            yiq.yz = float2(yiq.y * cs - yiq.z * sn, yiq.y * sn + yiq.z * cs);
            col = float3(dot(yiq, float3(1.0, 0.956, 0.621)), dot(yiq, float3(1.0, -0.272, -0.647)), dot(yiq, float3(1.0, -1.106, 1.703)));
        }
    }

    if (u.staticAmt > 0.0) {                                         // channel-change static
        float n = hash(floor(in.pos.xy / 2.0) + fract(u.time * 61.0) * 500.0);
        float bars = 0.8 + 0.2 * sin(in.uv.y * 40.0 + u.time * 90.0);
        col = mix(col, float3(n * bars), saturate(u.staticAmt));
    }
    col = col * (1.0 + u.powerGlow) + u.powerGlow * 0.35;
    return float4(saturate(col), 1.0);
}

// Phosphor afterglow: keep the brighter of this frame and the decayed last one.
struct Out2 { float4 screen [[color(0)]]; float4 hist [[color(1)]]; };
fragment Out2 fpersist(VOut in [[stage_in]],
                       texture2d<float> cur [[texture(0)]],
                       texture2d<float> prev [[texture(1)]],
                       constant U& u [[buffer(0)]]) {
    uint2 p = uint2(in.pos.xy);
    float3 c = cur.read(p).rgb;
    float3 h = max(prev.read(p).rgb * u.decay - 0.003, 0.0);
    float3 o = max(c, h);
    Out2 r; r.screen = float4(o, 1.0); r.hist = float4(o, 1.0);
    return r;
}

// Demo recorder: copy the finished frame into a video frame.
fragment float4 fcopy(VOut in [[stage_in]], texture2d<float> src [[texture(0)]]) {
    return float4(src.sample(S, in.uv).rgb, 1.0);
}
"""

// MARK: - Looks

struct P {
    var curve: Float = 0, scan: Float = 0, mask: Float = 0, bloom: Float = 0, lineSize: Float = 3
    var aberr: Float = 0, vignette: Float = 0, noise: Float = 0, bright: Float = 1
    var p0: Float = 0, p1: Float = 0, p2: Float = 0
}

struct U {
    var res: SIMD2<Float> = .zero
    var time: Float = 0
    var audio: Float = 0
    var mouse: SIMD2<Float> = .zero
    var logoPos: SIMD2<Float> = .zero
    var logoSize: SIMD2<Float> = .zero
    var saver: Float = 0
    var flash: Float = 0
    var logoColor: SIMD4<Float> = .zero
    var staticAmt: Float = 0
    var degauss: Float = 0
    var powerX: Float = 1
    var powerY: Float = 1
    var powerGlow: Float = 0
    var osdAlpha: Float = 0
    var wall: Float = 0
    var mode: Int32 = 0
    var aspect: Float = 1
    var hover: Int32 = -1
    var decay: Float = 0
    var pad: Float = 0
}

// Intensity keyframes: clean → subtle → classic → arcade
let looks: [P] = [
    P(),
    P(curve: 0.02, scan: 0.35, mask: 0.15, bloom: 0.15, lineSize: 3, aberr: 0.5, vignette: 0.15, noise: 0.015, bright: 1.12),
    P(curve: 0.045, scan: 0.6, mask: 0.3, bloom: 0.3, lineSize: 4, aberr: 1.0, vignette: 0.25, noise: 0.03, bright: 1.35),
    P(curve: 0.08, scan: 0.85, mask: 0.45, bloom: 0.45, lineSize: 6, aberr: 1.8, vignette: 0.35, noise: 0.05, bright: 1.6),
]

func look(_ x: Float) -> P {
    let s = min(max(x, 0), 1) * 3
    let i = min(Int(s), 2), f = s - Float(i)
    let a = looks[i], b = looks[i + 1]
    func m(_ x: Float, _ y: Float) -> Float { x + (y - x) * f }
    return P(curve: m(a.curve, b.curve), scan: m(a.scan, b.scan), mask: m(a.mask, b.mask), bloom: m(a.bloom, b.bloom),
             lineSize: m(a.lineSize, b.lineSize), aberr: m(a.aberr, b.aberr), vignette: m(a.vignette, b.vignette),
             noise: m(a.noise, b.noise), bright: m(a.bright, b.bright))
}

func tuned(_ base: P, mode: Int) -> P {
    var u = base
    switch mode {
    case 1, 2: u.mask = 0; u.scan = max(u.scan, 0.55); u.bloom = max(u.bloom, 0.35); u.aberr = 0; u.bright = max(u.bright, 1.2)
    case 3: u.curve *= 0.6; u.scan = 0.25; u.mask = 0; u.lineSize = 3; u.noise = max(u.noise, 0.05)
    case 4: u.mask = 0; u.scan *= 0.5; u.bright = 1
    case 5: u.mask = 0; u.scan *= 0.3; u.bright = 1; u.lineSize = max(u.lineSize, 3)
    case 6: u.mask = 0; u.scan = 0.3; u.noise = 0.1; u.bright = 1; u.curve = 0
    case 7: u.mask = 0; u.scan = 0.15; u.noise = 0.02; u.bright = 1
    case 8: u.curve = 0; u.scan = 0; u.mask = 0; u.noise = 0; u.vignette = 0.05; u.bright = 1; u.lineSize = max(u.lineSize, 4)
    case 9: u.mask = 0; u.scan = 0.5; u.lineSize = 3; u.aberr = 2; u.bright = 1
    case 10: u.mask *= 0.5; u.scan *= 0.6; u.bright = 1.1
    case 11: u = P()
    default: break
    }
    return u
}

let modeNames = ["CRT Color", "Green Terminal", "Amber Terminal", "VHS Tape", "Neon Edges", "ASCII",
                 "Night Vision", "Thermal Camera", "Handheld LCD", "Hologram", "Flashlight"]
let wallLabels = modeNames + ["Power Off"]
let phosphor = Color(red: 0.45, green: 1.0, blue: 0.55)

func hsv(_ h: Float) -> SIMD4<Float> {
    let c = NSColor(hue: CGFloat(h), saturation: 0.85, brightness: 1, alpha: 1)
    return SIMD4(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent), 1)
}

func haptic(_ p: NSHapticFeedbackManager.FeedbackPattern = .alignment) {
    NSHapticFeedbackManager.defaultPerformer.perform(p, performanceTime: .now)
}

// MARK: - Settings store (drives the Remote UI)

final class Store: ObservableObject {
    static let shared = Store()
    private let d = UserDefaults.standard
    @Published var enabled: Bool { didSet { d.set(enabled, forKey: "enabled") } }
    @Published var mode: Int { didSet { d.set(mode, forKey: "mode") } }
    @Published var intensity: Double { didSet { d.set(intensity, forKey: "intensity") } }
    @Published var curvature: Bool { didSet { d.set(curvature, forKey: "curvature") } }
    @Published var afterglow: Bool { didSet { d.set(afterglow, forKey: "afterglow") } }
    @Published var ripples: Bool { didSet { d.set(ripples, forKey: "ripples") } }
    @Published var warp: Bool { didSet { d.set(warp, forKey: "warp") } }
    @Published var batterySaver: Bool { didSet { d.set(batterySaver, forKey: "batterySaver") } }
    @Published var saverMinutes: Int { didSet { d.set(saverMinutes, forKey: "saverMinutes") } }
    @Published var problem: String?
    @Published var saverActive = false
    @Published var wallActive = false
    @Published var gpuLevel = 0
    @Published var expanded = false
    @Published var pinned = false
    @Published var recording = false

    init() {
        enabled = d.object(forKey: "enabled") as? Bool ?? true
        mode = min(d.integer(forKey: "mode"), modeNames.count - 1)
        intensity = d.object(forKey: "intensity") as? Double ?? 0.66
        curvature = d.object(forKey: "curvature") as? Bool ?? true
        afterglow = d.object(forKey: "afterglow") as? Bool ?? true
        ripples = d.object(forKey: "ripples") as? Bool ?? true
        warp = d.object(forKey: "warp") as? Bool ?? false
        batterySaver = d.object(forKey: "batterySaver") as? Bool ?? true
        saverMinutes = d.object(forKey: "saverMinutes") as? Int ?? 0
    }
}

// MARK: - Demo recorder
// Screen recorders can't see CRT's overlay (it's hidden from capture so CRT never
// films itself), so CRT records its own finished frames to ~/Movies as an MP4
// sized for social (1920 wide, H.264).

final class Recorder {
    let url: URL
    let writer: AVAssetWriter
    let input: AVAssetWriterInput
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    let width: Int, height: Int
    var cache: CVMetalTextureCache?
    var firstTime: CFTimeInterval?
    let started = CACurrentMediaTime()
    let queue = DispatchQueue(label: "crt.recorder")

    init?(aspect: CGFloat) {
        width = 1920
        height = Int((1920 / aspect / 2).rounded()) * 2
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let dir = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
        url = dir.appendingPathComponent("CRT Demo \(fmt.string(from: Date())).mp4")
        guard let w = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return nil }
        writer = w
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 20_000_000,
                                              AVVideoExpectedSourceFrameRateKey: 60,
                                              AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel]])
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()])
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)
        CVMetalTextureCacheCreate(nil, nil, App.device, nil, &cache)
    }

    func nextTarget() -> (CVPixelBuffer, CVMetalTexture, MTLTexture)? {
        guard input.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool, let cache else { return nil }
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let pb else { return nil }
        var cvt: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, width, height, 0, &cvt)
        guard let cvt, let tex = CVMetalTextureGetTexture(cvt) else { return nil }
        return (pb, cvt, tex)
    }

    func append(_ pb: CVPixelBuffer, at t: CFTimeInterval) {
        queue.async {
            if self.firstTime == nil { self.firstTime = t }
            let time = CMTime(seconds: t - self.firstTime!, preferredTimescale: 6000)
            if self.input.isReadyForMoreMediaData { self.adaptor.append(pb, withPresentationTime: time) }
        }
    }

    func finish(_ done: @escaping (URL?) -> Void) {
        queue.async {
            self.input.markAsFinished()
            self.writer.finishWriting {
                let ok = self.writer.status == .completed && self.firstTime != nil
                DispatchQueue.main.async { done(ok ? self.url : nil) }
            }
        }
    }
}

// MARK: - Overlay window + view

final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

final class CRTView: MTKView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) { App.shared.wallClick() }
    override func keyDown(with event: NSEvent) {
        switch Int(event.keyCode) {
        case kVK_Escape: App.shared.exitWall()
        default: super.keyDown(with: event)
        }
    }
}

// MARK: - Per-screen overlay

final class ScreenCRT: NSObject, MTKViewDelegate, SCStreamOutput, SCStreamDelegate {
    let screen: NSScreen
    let window: OverlayWindow
    let view: CRTView
    let displayID: CGDirectDisplayID
    var stream: SCStream?
    var cache: CVMetalTextureCache?
    let lock = NSLock()
    var latest: CVPixelBuffer?
    let queue = DispatchQueue(label: "crt.capture", qos: .userInteractive)
    var curTex: MTLTexture?
    var hist: [MTLTexture] = []
    var histIndex = 0
    var lastTime = CACurrentMediaTime()

    // Safety bookkeeping
    let inFlight = DispatchSemaphore(value: 2)   // never queue more than 2 frames on the GPU
    var skippingSince: CFTimeInterval?
    var lastCallback: CFTimeInterval = 0
    var lastFrame: CFTimeInterval = 0
    let createdAt = CACurrentMediaTime()
    var gpuMS: Double = 0
    var dead = false

    // Screensaver logo physics (uv space)
    var logoPos = SIMD2<Float>(0.3, 0.4)
    var logoVel = SIMD2<Float>(0.11, 0.11)
    var hue = Float.random(in: 0...1)
    var flash: Float = 0

    init(screen: NSScreen, fps: Int, scale: CGFloat, interactive: Bool) {
        self.screen = screen
        displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) ?? 0
        window = OverlayWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        view = CRTView(frame: NSRect(origin: .zero, size: screen.frame.size), device: App.device)
        super.init()

        window.setFrame(screen.frame, display: false)
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = !interactive
        window.sharingType = .none
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.alphaValue = 0          // invisible until a fresh frame arrives

        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.preferredFramesPerSecond = fps
        view.autoResizeDrawable = false
        let s = screen.backingScaleFactor * scale
        view.drawableSize = CGSize(width: screen.frame.width * s, height: screen.frame.height * s)
        view.layer?.isOpaque = false
        if let ml = view.layer as? CAMetalLayer {
            ml.allowsNextDrawableTimeout = true
            ml.maximumDrawableCount = 3
            if let cs = screen.colorSpace?.cgColorSpace { ml.colorspace = cs }
        }
        view.delegate = self
        window.contentView = view

        logoVel.y *= Float(screen.frame.width / screen.frame.height)
        CVMetalTextureCacheCreate(nil, nil, App.device, nil, &cache)
        window.orderFrontRegardless()
    }

    func setInteractive(_ on: Bool) {
        window.ignoresMouseEvents = !on
        if on { window.makeFirstResponder(view) }
    }

    /// While recording a demo, the Remote and the pointer are captured too, so they appear in the video.
    func startCapture(content: SCShareableContent, fps: Int, recording: Bool) {
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else { return }
        let pid = getpid()
        let me = content.applications.filter { $0.processID == pid }
        let filter: SCContentFilter
        if !me.isEmpty {
            let remoteID = CGWindowID(App.shared.remote.panel.windowNumber)
            let keep = recording ? content.windows.filter { $0.windowID == remoteID } : []
            filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: keep)
        } else {
            filter = SCContentFilter(display: display, excludingWindows: content.windows.filter { $0.owningApplication?.processID == pid })
        }
        let cfg = SCStreamConfiguration()
        let scale = screen.backingScaleFactor
        cfg.width = Int(screen.frame.width * scale)
        cfg.height = Int(screen.frame.height * scale)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.queueDepth = 5
        cfg.showsCursor = recording
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        do {
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        } catch { NSLog("CRT: \(error)"); App.shared.captureFailed("couldn't start capture"); return }
        s.startCapture { err in
            if let err { NSLog("CRT capture error: \(err)"); DispatchQueue.main.async { App.shared.captureFailed("capture didn't start") } }
        }
        stream = s
    }

    /// Instantly remove this overlay so the real screen shows.
    func stop() {
        dead = true
        window.alphaValue = 0
        window.orderOut(nil)
        view.isPaused = true
        view.delegate = nil
        stream?.stopCapture(completionHandler: nil)
        stream = nil
        lock.lock(); latest = nil; lock.unlock()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sb.isValid else { return }
        let now = CACurrentMediaTime()
        lock.lock(); lastCallback = now; lock.unlock()
        guard type == .screen,
              let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = att.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = sb.imageBuffer else { return }
        lock.lock(); latest = pb; lastFrame = now; lock.unlock()
    }


    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("CRT stream stopped: \(error)")
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.dead else { return }
            self.window.alphaValue = 0
            App.shared.captureFailed("screen capture stopped")
        }
    }

    func times() -> (callback: CFTimeInterval, frame: CFTimeInterval) {
        lock.lock(); defer { lock.unlock() }
        return (lastCallback, lastFrame)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { curTex = nil; hist = [] }

    func ensureTargets(_ w: Int, _ h: Int) {
        if let c = curTex, c.width == w, c.height == h, hist.count == 2 { return }
        func make(_ fmt: MTLPixelFormat) -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: w, height: h, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            return App.device.makeTexture(descriptor: d)!
        }
        curTex = make(.bgra8Unorm)
        hist = [make(.rgba16Float), make(.rgba16Float)]
    }

    func updateSaver(dt: Float, size: SIMD2<Float>) {
        flash = max(0, flash - dt * 2.5)
        guard App.shared.saverLevel > 0 else { return }
        logoPos += logoVel * dt
        let half = size / 2
        var hitX = false, hitY = false
        if logoPos.x - half.x < 0 { logoPos.x = half.x; logoVel.x = abs(logoVel.x); hitX = true }
        if logoPos.x + half.x > 1 { logoPos.x = 1 - half.x; logoVel.x = -abs(logoVel.x); hitX = true }
        if logoPos.y - half.y < 0 { logoPos.y = half.y; logoVel.y = abs(logoVel.y); hitY = true }
        if logoPos.y + half.y > 1 { logoPos.y = 1 - half.y; logoVel.y = -abs(logoVel.y); hitY = true }
        if hitX || hitY { hue = (hue + Float.random(in: 0.2...0.6)).truncatingRemainder(dividingBy: 1) }
        if hitX && hitY { flash = 1 }
    }

    func draw(in view: MTKView) {
        guard !dead else { return }
        let now = CACurrentMediaTime()

        // GPU backpressure: skip the frame instead of blocking; bail out if stuck > 1 s.
        if inFlight.wait(timeout: .now()) == .timedOut {
            if skippingSince == nil { skippingSince = now }
            if now - skippingSince! > 1.0 { App.shared.emergency("The GPU stopped keeping up, so CRT turned itself off.") }
            return
        }
        skippingSince = nil

        lock.lock(); let pb = latest; lock.unlock()
        var cvTex: CVMetalTexture?
        if let pb, let cache {
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm,
                CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), 0, &cvTex)
        }
        guard let cvTex, let tex = CVMetalTextureGetTexture(cvTex),
              let rpd = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let cb = App.queue.makeCommandBuffer() else { inFlight.signal(); return }

        let app = App.shared
        if window.alphaValue < 1 && !app.poweringOff {          // first good frame
            window.alphaValue = 1
            if app.powerPendingOn { app.powerPendingOn = false; app.powerStart = now }
        }

        let dt = Float(min(now - lastTime, 0.1)); lastTime = now
        let w = Int(view.drawableSize.width), h = Int(view.drawableSize.height)
        ensureTargets(w, h)

        let fps = Float(max(view.preferredFramesPerSecond, 1))
        let scale = Float(w) / Float(screen.frame.width * screen.backingScaleFactor)
        var params = app.channelLooks()
        for i in params.indices { params[i].lineSize = max(params[i].lineSize * scale, 2); params[i].aberr *= scale }

        var u = app.frameUniforms(now)
        u.res = SIMD2(Float(w), Float(h))
        u.aspect = u.res.x / u.res.y
        u.decay = pow(u.decay, 60 / fps)
        let m = NSEvent.mouseLocation, f = screen.frame
        let mu = SIMD2(Float((m.x - f.minX) / f.width), Float(1 - (m.y - f.minY) / f.height))
        u.mouse = mu
        if Store.shared.wallActive && f.contains(m) {
            u.hover = Int32(min(Int(mu.y * 3), 2) * 4 + min(Int(mu.x * 4), 3))
        }
        let lw: Float = 0.2
        u.logoSize = SIMD2(lw, lw * 0.45 * u.aspect)
        updateSaver(dt: dt, size: u.logoSize)
        u.logoPos = logoPos
        u.logoColor = hsv(hue)
        u.flash = flash

        var rips = [SIMD4<Float>](repeating: SIMD4(0, 0, -1, 0), count: 8)
        if Store.shared.ripples {
            for (i, r) in app.rippleList.suffix(8).enumerated() {
                rips[i] = SIMD4(Float((r.p.x - f.minX) / f.width), Float(1 - (r.p.y - f.minY) / f.height), Float(now - r.t), 0)
            }
        }

        let p1 = MTLRenderPassDescriptor()
        p1.colorAttachments[0].texture = curTex
        p1.colorAttachments[0].loadAction = .dontCare
        p1.colorAttachments[0].storeAction = .store
        if let e = cb.makeRenderCommandEncoder(descriptor: p1) {
            e.setRenderPipelineState(App.effectPipeline)
            e.setFragmentTexture(tex, index: 0)
            e.setFragmentTexture(App.logoTexture, index: 1)
            e.setFragmentTexture(app.osdTexture, index: 2)
            e.setFragmentTexture(App.labelTexture, index: 3)
            e.setFragmentBytes(&u, length: MemoryLayout<U>.stride, index: 0)
            e.setFragmentBytes(&rips, length: MemoryLayout<SIMD4<Float>>.stride * 8, index: 1)
            e.setFragmentBytes(&params, length: MemoryLayout<P>.stride * params.count, index: 2)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            e.endEncoding()
        }

        let prev = hist[histIndex]; histIndex ^= 1
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[1].texture = hist[histIndex]
        rpd.colorAttachments[1].loadAction = .dontCare
        rpd.colorAttachments[1].storeAction = .store
        if let e = cb.makeRenderCommandEncoder(descriptor: rpd) {
            e.setRenderPipelineState(App.persistPipeline)
            e.setFragmentTexture(curTex, index: 0)
            e.setFragmentTexture(prev, index: 1)
            e.setFragmentBytes(&u, length: MemoryLayout<U>.stride, index: 0)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            e.endEncoding()
        }
        // Demo recording: copy the main display's finished frame into the video.
        var recFrame: (CVPixelBuffer, CVMetalTexture, MTLTexture)?
        let rec = app.recorder
        if let rec, self === app.screens.first, let target = rec.nextTarget() {
            let p3 = MTLRenderPassDescriptor()
            p3.colorAttachments[0].texture = target.2
            p3.colorAttachments[0].loadAction = .dontCare
            p3.colorAttachments[0].storeAction = .store
            if let e = cb.makeRenderCommandEncoder(descriptor: p3) {
                e.setRenderPipelineState(App.copyPipeline)
                e.setFragmentTexture(hist[histIndex], index: 0)
                e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                e.endEncoding()
                recFrame = target
            }
        }

        cb.present(drawable)
        let sem = inFlight
        cb.addCompletedHandler { [weak self] cb in
            _ = cvTex; _ = pb
            if let recFrame, let rec { _ = recFrame.1; rec.append(recFrame.0, at: now) }
            sem.signal()
            let ms = (cb.gpuEndTime - cb.gpuStartTime) * 1000
            let failed = cb.status == .error
            DispatchQueue.main.async {
                guard let self else { return }
                if failed { App.shared.emergency("The GPU reported an error, so CRT turned itself off."); return }
                if ms > 0 { self.gpuMS = self.gpuMS * 0.9 + ms * 0.1 }
            }
        }
        cb.commit()
    }
}

// MARK: - Main-thread watchdog
// If the main thread (which draws the overlay) stops responding for 3 s, the
// process exits, which removes the overlay. Next launch starts with the effect off.

enum Watchdog {
    static var beat = CACurrentMediaTime()
    static var paused = false
    static var timer: DispatchSourceTimer?

    static func start() {
        let hb = Timer(timeInterval: 0.2, repeats: true) { _ in beat = CACurrentMediaTime() }
        RunLoop.main.add(hb, forMode: .common)
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
        t.schedule(deadline: .now() + 1, repeating: 0.5)
        t.setEventHandler {
            guard !paused else { beat = CACurrentMediaTime(); return }
            if CACurrentMediaTime() - beat > 3.0 {
                UserDefaults.standard.set("CRT froze, so it quit itself to give you your screen back.", forKey: "lastProblem")
                UserDefaults.standard.synchronize()
                _exit(3)
            }
        }
        t.resume()
        timer = t
    }
}

// MARK: - Remote UI (SwiftUI + Liquid Glass)

struct Scanlines: View {
    var body: some View {
        Canvas { ctx, size in
            var y: CGFloat = 0
            while y < size.height { ctx.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 1)), with: .color(.black)); y += 3 }
        }
        .allowsHitTesting(false)
    }
}

struct ChannelScreen: View {
    @ObservedObject var s: Store
    var body: some View {
        let on = s.enabled
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 16).fill(Color.black.opacity(0.88))
            RadialGradient(colors: [phosphor.opacity(on ? 0.18 : 0), .clear], center: .center, startRadius: 0, endRadius: 140)
            VStack(alignment: .leading, spacing: 3) {
                Text(on ? String(format: "CH %02d", s.mode + 1) : "CH --")
                    .font(.system(size: 34, weight: .heavy, design: .monospaced))
                    .contentTransition(.numericText(value: Double(s.mode)))
                Text(on ? (s.wallActive ? "TV WALL" : modeNames[s.mode].uppercased()) : "STANDBY")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .tracking(2.5)
            }
            .foregroundStyle(phosphor.opacity(on ? 1 : 0.3))
            .shadow(color: phosphor.opacity(on ? 0.9 : 0), radius: 7)
            .padding(.horizontal, 18)
            Scanlines().opacity(0.3)
            if s.recording {
                Text("● REC")
                    .font(.system(size: 11, weight: .heavy, design: .monospaced))
                    .foregroundStyle(.red).shadow(color: .red, radius: 5)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(10)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.14), lineWidth: 1))
        .frame(height: 84)
        .animation(.snappy(duration: 0.25), value: s.mode)
        .animation(.easeInOut(duration: 0.3), value: s.enabled)
    }
}

struct KnobView: View {
    let mode: Int
    let count = modeNames.count
    let size: CGFloat = 108
    func angle(_ i: Int) -> Double { -150 + Double(i) * 300 / Double(count - 1) }

    var body: some View {
        ZStack {
            ForEach(0..<count, id: \.self) { i in
                Capsule()
                    .fill(i == mode ? phosphor : Color.white.opacity(0.28))
                    .frame(width: 2.5, height: i == mode ? 10 : 6)
                    .shadow(color: i == mode ? phosphor : .clear, radius: 4)
                    .offset(y: -size / 2 + 6)
                    .rotationEffect(.degrees(angle(i)))
            }
            Circle()
                .fill(Color.white.opacity(0.001))
                .frame(width: 70, height: 70)
                .glassEffect(.regular.interactive(), in: Circle())
            Capsule()
                .fill(Color.white.opacity(0.92))
                .frame(width: 3, height: 15)
                .offset(y: -22)
                .rotationEffect(.degrees(angle(mode)))
        }
        .frame(width: size, height: size)
        .contentShape(Circle())
        .animation(.spring(response: 0.28, dampingFraction: 0.62), value: mode)
        .gesture(DragGesture(minimumDistance: 0).onChanged { v in
            let dx = v.location.x - size / 2, dy = v.location.y - size / 2
            guard dx * dx + dy * dy > 100 else { return }
            let a = max(-150, min(150, atan2(dx, -dy) * 180 / .pi))
            let i = Int(((a + 150) / (300 / Double(count - 1))).rounded())
            if i != Store.shared.mode { App.shared.setMode(i); haptic() }
        })
        .help("Twist on the trackpad or drag to tune")
    }
}

struct Meter: View {
    @ObservedObject var s: Store
    let bars = 10
    func color(_ i: Int) -> Color {
        i < 5 ? phosphor : (i < 8 ? Color(red: 1, green: 0.75, blue: 0.2) : Color(red: 1, green: 0.35, blue: 0.3))
    }
    var name: String {
        s.intensity < 0.05 ? "CLEAN" : s.intensity < 0.4 ? "SUBTLE" : s.intensity < 0.78 ? "CLASSIC" : "ARCADE"
    }
    var body: some View {
        VStack(spacing: 7) {
            GeometryReader { geo in
                HStack(alignment: .bottom, spacing: 3) {
                    ForEach(0..<bars, id: \.self) { i in
                        let lit = Double(i) < s.intensity * Double(bars) - 0.01
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(lit ? color(i) : Color.white.opacity(0.13))
                            .frame(width: 5, height: 16 + CGFloat(i) * 4)
                            .shadow(color: lit ? color(i).opacity(0.7) : .clear, radius: 3)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                    let nv = min(max(Double(v.location.x / geo.size.width), 0), 1)
                    if Int(nv * 10) != Int(s.intensity * 10) { haptic() }
                    s.intensity = nv
                })
            }
            .frame(width: 80, height: 54)
            Text(name).font(.system(size: 10, weight: .bold, design: .monospaced)).tracking(1.5).foregroundStyle(.secondary)
        }
        .help("Pinch on the trackpad or drag for intensity")
    }
}

/// A round glass key with a small caption, like a button on a real remote.
struct RemoteKey: View {
    let icon: String, caption: String
    var on = false
    var tint: Color = phosphor
    let action: () -> Void
    var body: some View {
        VStack(spacing: 5) {
            Group {
                if on {
                    Button(action: action) { Image(systemName: icon).font(.system(size: 15, weight: .semibold)).frame(width: 34, height: 34) }
                        .buttonStyle(.glassProminent).tint(tint.opacity(0.7))
                } else {
                    Button(action: action) { Image(systemName: icon).font(.system(size: 15, weight: .semibold)).frame(width: 34, height: 34) }
                        .buttonStyle(.glass)
                }
            }
            .buttonBorderShape(.circle)
            Text(caption)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .tracking(1.2)
                .foregroundStyle(on ? tint : Color.white.opacity(0.55))
        }
        .frame(maxWidth: .infinity)
    }
}

struct Caption: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 9, weight: .bold, design: .monospaced)).tracking(1.5).foregroundStyle(Color.white.opacity(0.5))
    }
}

let remoteTint = Color(red: 0.02, green: 0.26, blue: 0.13)

struct RemoteView: View {
    @ObservedObject var s = Store.shared
    @State var curveHover = false
    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 14) {
                ChannelScreen(s: s)
                    .overlay(alignment: .bottomTrailing) { Caption(text: "SWIPE ⇆").padding(10) }
                Button { App.shared.togglePower() } label: {
                    Image(systemName: "power").font(.system(size: 20, weight: .bold)).frame(width: 46, height: 46)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .foregroundStyle(s.enabled ? phosphor : Color.white.opacity(0.6))
                .shadow(color: s.enabled ? phosphor.opacity(0.7) : .clear, radius: 8)
            }

            HStack(alignment: .bottom, spacing: 26) {
                VStack(spacing: 4) { KnobView(mode: s.mode); Caption(text: "TWIST TO TUNE") }
                VStack(spacing: 4) { Meter(s: s); Caption(text: "PINCH") }
            }

            HStack(spacing: 4) {
                RemoteKey(icon: "drop.fill", caption: "RIPPLE", on: s.ripples) { s.ripples.toggle() }
                RemoteKey(icon: "tv", caption: "CURVE", on: s.warp, tint: .orange) { s.warp.toggle() }
                    .onHover { h in withAnimation(.snappy) { curveHover = h } }
                RemoteKey(icon: "square.grid.3x3.fill", caption: "WALL", on: s.wallActive) { App.shared.toggleWall() }
                RemoteKey(icon: "sparkles.tv", caption: "SAVER", on: s.saverActive) { App.shared.setSaver(!s.saverActive) }
                RemoteKey(icon: "tornado", caption: "DEGAUSS") { App.shared.degauss() }
                RemoteKey(icon: s.recording ? "stop.fill" : "record.circle", caption: s.recording ? "STOP" : "REC",
                          on: s.recording, tint: .red) { App.shared.toggleRecording() }
            }

            if curveHover {
                Label("Curves the picture like real glass. Because CRT draws over your screen, your pointer won't line up with what you see near the edges.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
            }
            if let p = s.problem {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(p).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button { s.problem = nil } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
                .padding(10)
                .glassEffect(.regular.tint(.orange.opacity(0.25)), in: RoundedRectangle(cornerRadius: 12))
            }
            if s.gpuLevel > 0 {
                Text(s.gpuLevel == 1 ? "Running at 30 fps to spare the GPU" : "Running at 30 fps, half resolution, to spare the GPU")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(width: 380)
        .environment(\.colorScheme, .dark)
        .glassEffect(.regular.tint(remoteTint.opacity(0.55)), in: RoundedRectangle(cornerRadius: 32))
        .onChange(of: s.problem) { App.shared.remote.resizeSoon() }
        .onChange(of: curveHover) { App.shared.remote.resizeSoon() }
        .onChange(of: s.gpuLevel) { App.shared.remote.resizeSoon() }
    }
}

final class RemotePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// The floating glass remote: drops out of the notch, handles trackpad gestures.
final class Remote: NSObject {
    let panel: RemotePanel
    let host: NSHostingView<RemoteView>
    var visible = false
    var lastInside = CACurrentMediaTime()
    var hoverSince: CFTimeInterval?
    var lastGesture: CFTimeInterval = 0
    var accX: CGFloat = 0, accY: CGFloat = 0, swipeFired = false
    var accRot: CGFloat = 0
    var lastStage = 0
    var touched = false   // the pointer has been over the remote at least once

    override init() {
        host = NSHostingView(rootView: RemoteView())
        panel = RemotePanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 300),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.acceptsMouseMovedEvents = true
        panel.contentView = host

        NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify, .rotate, .pressure]) { [weak self] e in
            guard let self, e.window === self.panel else { return e }
            return self.handle(e) ? nil : e
        }
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
    }

    // Trackpad gestures over the remote
    func handle(_ e: NSEvent) -> Bool {
        lastGesture = CACurrentMediaTime()
        switch e.type {
        case .scrollWheel:                                   // swipe = change channel
            if !e.momentumPhase.isEmpty { return true }
            if e.phase.contains(.began) { accX = 0; accY = 0; swipeFired = false }
            accX += e.scrollingDeltaX; accY += e.scrollingDeltaY
            if !swipeFired && abs(accX) > 36 && abs(accX) > abs(accY) * 1.4 {
                swipeFired = true
                App.shared.channel(accX < 0 ? 1 : -1)
                haptic(.levelChange)
            }
            if e.phase.contains(.ended) || e.phase.contains(.cancelled) { accX = 0; accY = 0; swipeFired = false }
            return true
        case .magnify:                                       // pinch = intensity
            let s = Store.shared
            let old = Int(s.intensity * 10)
            s.intensity = min(max(s.intensity + Double(e.magnification) * 0.9, 0), 1)
            if Int(s.intensity * 10) != old { haptic() }
            return true
        case .rotate:                                        // twist = tuning knob, with detents
            accRot += CGFloat(e.rotation)
            while accRot <= -22 { accRot += 22; App.shared.channel(1); haptic() }
            while accRot >= 22 { accRot -= 22; App.shared.channel(-1); haptic() }
            if e.phase.contains(.ended) { accRot = 0 }
            return true
        case .pressure:                                      // press hard = degauss
            if e.stage >= 2 && lastStage < 2 { App.shared.degauss() }
            lastStage = e.stage
            return false
        default:
            return false
        }
    }

    /// The notch (or a thin strip at the top centre on screens without one).
    func hotzone(_ s: NSScreen) -> NSRect {
        let f = s.frame
        if s.safeAreaInsets.top > 0, let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea {
            let w = max(f.width - l.width - r.width, 120)
            return NSRect(x: f.midX - w / 2, y: f.maxY - s.safeAreaInsets.top, width: w, height: s.safeAreaInsets.top)
        }
        return NSRect(x: f.midX - 130, y: f.maxY - 3, width: 260, height: 3)
    }

    func targetFrame(on s: NSScreen) -> NSRect {
        let size = host.fittingSize
        let inset = s.safeAreaInsets.top > 0 ? s.safeAreaInsets.top : (s.frame.maxY - s.visibleFrame.maxY)
        return NSRect(x: s.frame.midX - size.width / 2, y: s.frame.maxY - inset - 8 - size.height,
                      width: size.width, height: size.height)
    }

    func show(on target: NSScreen? = nil, pinned: Bool) {
        let m = NSEvent.mouseLocation
        guard let s = target ?? NSScreen.screens.first(where: { $0.frame.contains(m) }) ?? NSScreen.main else { return }
        touched = !pinned
        lastInside = CACurrentMediaTime()
        let final = targetFrame(on: s)
        if visible { panel.setFrame(final, display: true, animate: true); return }
        visible = true
        panel.setFrame(final.offsetBy(dx: 0, dy: 22), display: false)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(final, display: true)
            panel.animator().alphaValue = 1
        }
    }

    func hide() {
        guard visible else { return }
        visible = false
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 0
            panel.animator().setFrame(panel.frame.offsetBy(dx: 0, dy: 16), display: true)
        }, completionHandler: { [weak self] in
            guard let self, !self.visible else { return }
            self.panel.orderOut(nil)
        })
    }

    func toggle() { visible ? hide() : show(pinned: true) }

    func resizeSoon() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.visible else { return }
            let size = self.host.fittingSize
            var f = self.panel.frame
            let top = f.maxY, mid = f.midX
            f.size = size
            f.origin = NSPoint(x: mid - size.width / 2, y: top - size.height)
            self.panel.setFrame(f, display: true, animate: true)
        }
    }

    func tick() {
        let now = CACurrentMediaTime()
        let m = NSEvent.mouseLocation
        let store = Store.shared
        // Reveal from the notch after a short hover.
        if !visible && !store.wallActive && NSEvent.pressedMouseButtons == 0,
           let s = NSScreen.screens.first(where: { hotzone($0).contains(m) }) {
            if hoverSince == nil { hoverSince = now }
            if now - hoverSince! > 0.12 { hoverSince = nil; show(on: s, pinned: false) }
        } else {
            hoverSince = nil
        }
        // Auto-hide when the pointer leaves (unless pinned or mid-gesture).
        if visible {
            let near = panel.frame.insetBy(dx: -28, dy: -28).contains(m) ||
                       NSScreen.screens.contains(where: { hotzone($0).contains(m) })
            if panel.frame.contains(m) { touched = true }
            if near || now - lastGesture < 0.6 || !touched { lastInside = now }
            else if now - lastInside > 0.7 { hide() }
        }
    }
}

// MARK: - App icon (drawn in code)

func drawIcon(_ s: CGFloat) {
    let pad = s * 0.1
    let body = NSRect(x: pad, y: pad, width: s - 2 * pad, height: s - 2 * pad)
    let bp = NSBezierPath(roundedRect: body, xRadius: s * 0.19, yRadius: s * 0.19)
    NSGradient(starting: NSColor(calibratedWhite: 0.26, alpha: 1), ending: NSColor(calibratedWhite: 0.07, alpha: 1))!.draw(in: bp, angle: -90)
    NSColor(white: 1, alpha: 0.14).setStroke(); bp.lineWidth = max(1, s * 0.008); bp.stroke()

    let scr = NSRect(x: body.minX + s * 0.08, y: body.minY + s * 0.2, width: body.width - s * 0.16, height: body.height - s * 0.28)
    let sp = NSBezierPath(roundedRect: scr, xRadius: s * 0.09, yRadius: s * 0.09)
    NSColor.black.setFill(); sp.fill()
    NSGraphicsContext.saveGraphicsState()
    sp.addClip()
    let c = NSPoint(x: scr.midX, y: scr.midY)
    NSGradient(colors: [NSColor(calibratedRed: 0.2, green: 0.95, blue: 0.45, alpha: 0.5), NSColor(calibratedRed: 0, green: 0.2, blue: 0.05, alpha: 0)])!
        .draw(fromCenter: c, radius: 0, toCenter: c, radius: scr.width * 0.62, options: [])
    let shadow = NSShadow(); shadow.shadowColor = NSColor(calibratedRed: 0.3, green: 1, blue: 0.5, alpha: 1); shadow.shadowBlurRadius = s * 0.035
    let para = NSMutableParagraphStyle(); para.alignment = .center
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: s * 0.2, weight: .heavy),
        .foregroundColor: NSColor(calibratedRed: 0.6, green: 1, blue: 0.7, alpha: 1), .shadow: shadow, .paragraphStyle: para]
    let str = NSAttributedString(string: "CRT", attributes: attrs)
    let th = str.size().height
    str.draw(in: NSRect(x: scr.minX, y: scr.midY - th / 2, width: scr.width, height: th))
    NSColor(white: 0, alpha: 0.38).setFill()
    var y = scr.minY
    while y < scr.maxY { NSRect(x: scr.minX, y: y, width: scr.width, height: max(1, s * 0.007)).fill(); y += max(2, s * 0.02) }
    NSGradient(starting: NSColor(white: 1, alpha: 0.16), ending: NSColor(white: 1, alpha: 0))!
        .draw(in: NSRect(x: scr.minX, y: scr.midY, width: scr.width, height: scr.height / 2), angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    for i in 0..<2 {
        let r = s * 0.032
        let cx = body.maxX - s * 0.13 - CGFloat(i) * s * 0.1, cy = body.minY + s * 0.1
        let kp = NSBezierPath(ovalIn: NSRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r))
        NSColor(calibratedWhite: 0.42, alpha: 1).setFill(); kp.fill()
    }
    let lr = s * 0.014
    NSColor(calibratedRed: 0.3, green: 1, blue: 0.45, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: body.minX + s * 0.11 - lr, y: body.minY + s * 0.1 - lr, width: 2 * lr, height: 2 * lr)).fill()
}

func iconImage(_ size: CGFloat) -> NSImage {
    NSImage(size: NSSize(width: size, height: size), flipped: false) { r in drawIcon(r.width); return true }
}

func exportIconset(_ dir: String) {
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let specs: [(String, Int)] = [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
                                  ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)]
    for (name, px) in specs {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: px, height: px)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        drawIcon(CGFloat(px))
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/icon_\(name).png"))
    }
}

// MARK: - App

final class App: NSObject, NSApplicationDelegate {
    static let shared = App()
    static var device: MTLDevice!
    static var queue: MTLCommandQueue!
    static var effectPipeline: MTLRenderPipelineState!
    static var persistPipeline: MTLRenderPipelineState!
    static var copyPipeline: MTLRenderPipelineState!
    static var logoTexture: MTLTexture!
    static var labelTexture: MTLTexture!
    static let startTime = CACurrentMediaTime()

    var recorder: Recorder?

    let store = Store.shared
    var remote: Remote!
    var screens: [ScreenCRT] = []
    var generation = 0
    var hotKeys: [EventHotKeyRef?] = []
    var rippleList: [(p: NSPoint, t: CFTimeInterval)] = []
    var rebuildPending = false
    var osdTexture: MTLTexture!

    // Animation clocks
    var staticStart: CFTimeInterval = 0
    var degaussStart: CFTimeInterval = 0
    var osdStart: CFTimeInterval = -10
    var powerStart: CFTimeInterval = 0
    var powerDir = true
    var powerPendingOn = false
    var poweringOff = false
    var powerToken = 0
    var wallLastInput: CFTimeInterval = 0

    // Safety state
    var failures: [CFTimeInterval] = []
    var systemAsleep = false

    // Screensaver
    var saverStart: CFTimeInterval = 0
    var saverLevel: Float = 0
    var onBattery = false

    var fps: Int { (store.batterySaver && onBattery) || store.gpuLevel >= 1 ? 30 : 60 }
    var renderScale: CGFloat { store.gpuLevel >= 2 ? 0.5 : 1 }
    var overlayWanted: Bool {
        (store.enabled || store.saverActive || poweringOff) && !systemAsleep && CGPreflightScreenCaptureAccess()
    }

    // MARK: Per-frame values

    func channelLooks() -> [P] {
        var base = look(Float(store.intensity))
        return (0..<12).map { i in
            var p = tuned(base, mode: i)
            return p
        }
    }

    func powerValue(_ now: CFTimeInterval) -> Float {
        if !(store.enabled || poweringOff) { return 1 }      // screensaver-only: no tube animation
        if powerPendingOn { return 0 }
        let t = Float((now - powerStart) / (powerDir ? 0.6 : 0.5))
        return powerDir ? min(max(t, 0), 1) : max(0, 1 - t)
    }

    func frameUniforms(_ now: CFTimeInterval) -> U {
        var u = U()
        u.time = Float(now - App.startTime)
        u.mode = Int32(store.mode)
        u.pad = store.warp ? 1 : 0
        // Phosphor afterglow: long trails on the mono-phosphor channels, a light smear elsewhere.
        u.decay = [1, 2].contains(store.mode) ? 0.94 : store.mode == 6 ? 0.92 : store.mode == 8 ? 0.6 : 0.84
        u.saver = saverLevel
        u.wall = store.wallActive ? 1 : 0
        u.staticAmt = Float(max(0, 1 - (now - staticStart) / 0.3))
        let dg = now - degaussStart
        u.degauss = dg < 1.8 ? Float(exp(-dg * 2.2)) : 0
        let ot = now - osdStart
        u.osdAlpha = ot < 1.6 ? 1 : Float(max(0, 1 - (ot - 1.6) / 0.4))
        // Power: dot → line → full picture (and back)
        let p = powerValue(now)
        if p < 1 {
            let line: Float = 0.006
            if p < 0.35 {
                let k = p / 0.35, e = k * k * (3 - 2 * k)
                u.powerX = max(e, 0.004); u.powerY = line; u.powerGlow = 1.8 * (1 - k) + 0.4
            } else {
                let k = (p - 0.35) / 0.65, e = 1 - pow(1 - k, 3)
                u.powerX = 1; u.powerY = line + (1 - line) * e; u.powerGlow = 0.5 * (1 - k)
            }
        }
        return u
    }

    // MARK: Launch

    func applicationDidFinishLaunching(_ n: Notification) {
        let d = UserDefaults.standard
        if d.bool(forKey: "running") {             // safe start after a bad exit
            store.enabled = false
            store.problem = d.string(forKey: "lastProblem") ?? "CRT didn't shut down cleanly last time, so it started with the effect off."
        }
        d.removeObject(forKey: "lastProblem")
        d.set(true, forKey: "running"); d.synchronize()

        NSApp.applicationIconImage = iconImage(512)
        buildMainMenu()

        guard let dev = MTLCreateSystemDefaultDevice() else { fatalError("No Metal device") }
        App.device = dev
        App.queue = dev.makeCommandQueue()
        do {
            let lib = try dev.makeLibrary(source: shaderSource, options: nil)
            let p1 = MTLRenderPipelineDescriptor()
            p1.vertexFunction = lib.makeFunction(name: "vmain")
            p1.fragmentFunction = lib.makeFunction(name: "feffect")
            p1.colorAttachments[0].pixelFormat = .bgra8Unorm
            App.effectPipeline = try dev.makeRenderPipelineState(descriptor: p1)
            let p2 = MTLRenderPipelineDescriptor()
            p2.vertexFunction = lib.makeFunction(name: "vmain")
            p2.fragmentFunction = lib.makeFunction(name: "fpersist")
            p2.colorAttachments[0].pixelFormat = .bgra8Unorm
            p2.colorAttachments[1].pixelFormat = .rgba16Float
            App.persistPipeline = try dev.makeRenderPipelineState(descriptor: p2)
            let p3 = MTLRenderPipelineDescriptor()
            p3.vertexFunction = lib.makeFunction(name: "vmain")
            p3.fragmentFunction = lib.makeFunction(name: "fcopy")
            p3.colorAttachments[0].pixelFormat = .bgra8Unorm
            App.copyPipeline = try dev.makeRenderPipelineState(descriptor: p3)
        } catch { fatalError("Shader error: \(error)") }
        App.logoTexture = makeLogo()
        App.labelTexture = makeLabels()
        osdTexture = makeOSD()

        remote = Remote()
        registerHotKeys()

        let nc = NotificationCenter.default
        nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleRebuild(after: 0.5)
        }
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.setAsleep(true) }
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.setAsleep(false) }
        }
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.setAsleep(true) }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in self?.setAsleep(false) }

        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self else { return }
            if self.remote.visible && !self.remote.panel.frame.contains(NSEvent.mouseLocation) { self.remote.hide() }
            guard self.store.ripples, !self.screens.isEmpty else { return }
            let now = CACurrentMediaTime()
            self.rippleList.append((NSEvent.mouseLocation, now))
            self.rippleList.removeAll { now - $0.t > 1.6 }
        }
        onBattery = Self.isOnBattery()
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)

        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            store.problem = "CRT needs Screen Recording access: System Settings → Privacy & Security → Screen & System Audio Recording. Then reopen CRT."
        }
        if store.enabled { powerPendingOn = true; powerDir = true }
        rebuild()
        remote.show(pinned: true)

        Watchdog.beat = CACurrentMediaTime()
        Watchdog.start()
        if ProcessInfo.processInfo.environment["CRT_TEST_FREEZE"] != nil {     // test hook for the watchdog
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { sleep(30) }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        remote.show(pinned: true)    // clicking the Dock icon brings up the remote
        return false
    }

    func applicationWillTerminate(_ n: Notification) {
        screens.forEach { $0.stop() }
        UserDefaults.standard.set(false, forKey: "running")
        UserDefaults.standard.synchronize()
    }

    func buildMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let am = NSMenu()
        let show = NSMenuItem(title: "Show Remote", action: #selector(showRemoteAction), keyEquivalent: "r")
        show.target = self
        am.addItem(show)
        am.addItem(.separator())
        am.addItem(NSMenuItem(title: "Quit CRT", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = am
        NSApp.mainMenu = main
    }
    @objc func showRemoteAction() { remote.show(pinned: true) }

    // Right-click the Dock icon: the Dock draws this menu, so it stays visible over the effect.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let m = NSMenu()
        func item(_ t: String, _ a: Selector, on: Bool = false, tag: Int = 0) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: ""); i.target = self; i.state = on ? .on : .off; i.tag = tag; return i
        }
        m.addItem(item("Show Remote", #selector(showRemoteAction)))
        m.addItem(item(store.saverActive ? "Stop Screensaver" : "Start Screensaver", #selector(dockSaver)))
        let sub = NSMenu()
        for mins in [0, 1, 5, 10] {
            sub.addItem(item(mins == 0 ? "Never" : "After \(mins) min idle", #selector(dockSaverTime(_:)), on: store.saverMinutes == mins, tag: mins))
        }
        let si = NSMenuItem(title: "Screensaver Starts", action: nil, keyEquivalent: ""); si.submenu = sub
        m.addItem(si)
        m.addItem(item("Battery Saver (30 fps unplugged)", #selector(dockBattery), on: store.batterySaver))
        m.addItem(.separator())
        let keys = NSMenuItem(title: "Emergency off: ⌃⌥⌘Q", action: nil, keyEquivalent: ""); keys.isEnabled = false
        m.addItem(keys)
        return m
    }
    @objc func dockSaver() { setSaver(!store.saverActive) }
    @objc func dockSaverTime(_ s: NSMenuItem) { store.saverMinutes = s.tag }
    @objc func dockBattery() { setBatterySaver(!store.batterySaver) }

    // MARK: Textures

    func textTexture(width: Int, height: Int, draw: () -> Void) -> MTLTexture {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        draw()
        NSGraphicsContext.restoreGraphicsState()
        return try! MTKTextureLoader(device: App.device).newTexture(cgImage: ctx.makeImage()!,
                                                                     options: [.SRGB: false, .origin: MTKTextureLoader.Origin.topLeft])
    }

    func makeLogo() -> MTLTexture {
        textTexture(width: 1024, height: 460) {
            let para = NSMutableParagraphStyle(); para.alignment = .center
            NSAttributedString(string: "CRT", attributes: [.font: NSFont.systemFont(ofSize: 300, weight: .black),
                .foregroundColor: NSColor.white, .paragraphStyle: para, .kern: 10]).draw(in: NSRect(x: 0, y: 95, width: 1024, height: 360))
            NSAttributedString(string: "· VIDEO ·", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 64, weight: .bold),
                .foregroundColor: NSColor.white, .paragraphStyle: para, .kern: 24]).draw(in: NSRect(x: 0, y: 5, width: 1024, height: 90))
        }
    }

    func makeOSD() -> MTLTexture {
        let ch = String(format: "CH %02d", store.mode + 1)
        let name = modeNames[store.mode].uppercased()
        return textTexture(width: 900, height: 240) {
            let para = NSMutableParagraphStyle(); para.alignment = .right
            NSAttributedString(string: ch, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 150, weight: .heavy),
                .foregroundColor: NSColor.white, .paragraphStyle: para]).draw(in: NSRect(x: 0, y: 60, width: 880, height: 180))
            NSAttributedString(string: name, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 48, weight: .bold),
                .foregroundColor: NSColor.white, .paragraphStyle: para, .kern: 6]).draw(in: NSRect(x: 0, y: 0, width: 880, height: 64))
        }
    }

    func makeLabels() -> MTLTexture {
        let rowH = 104, W = 1024
        return textTexture(width: W, height: rowH * 12) {
            let para = NSMutableParagraphStyle(); para.alignment = .center
            for (i, name) in wallLabels.enumerated() {
                let label = i < 11 ? String(format: "CH %02d  %@", i + 1, name.uppercased()) : "⏻  " + name.uppercased()
                NSAttributedString(string: label, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 50, weight: .bold),
                    .foregroundColor: NSColor.white, .paragraphStyle: para, .kern: 4])
                    .draw(in: NSRect(x: 0, y: rowH * (11 - i) + 18, width: W, height: rowH - 20))
            }
        }
    }

    // MARK: Actions

    func togglePower() { setPower(!store.enabled) }

    func setPower(_ on: Bool) {
        if on {
            poweringOff = false
            powerToken += 1
            store.problem = nil; failures = []; store.gpuLevel = 0
            store.enabled = true
            powerPendingOn = true; powerDir = true
            rebuild()
        } else {
            guard store.enabled else { return }
            store.enabled = false
            if store.wallActive { store.wallActive = false }
            guard screens.contains(where: { $0.window.alphaValue > 0 }) else { rebuild(); return }
            // Play the tube switching off, then fade the overlay away.
            poweringOff = true; powerDir = false; powerPendingOn = false
            powerStart = CACurrentMediaTime()
            powerToken += 1
            let tok = powerToken
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                guard let self, tok == self.powerToken else { return }
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.3
                    self.screens.forEach { $0.window.animator().alphaValue = 0 }
                }, completionHandler: { [weak self] in
                    guard let self, tok == self.powerToken else { return }
                    self.poweringOff = false
                    self.rebuild()
                })
            }
        }
    }

    func channel(_ delta: Int) {
        let n = modeNames.count
        setMode((store.mode + delta + n) % n)
    }

    func setMode(_ m: Int) {
        guard m != store.mode || !store.enabled else { return }
        store.mode = m
        staticStart = CACurrentMediaTime()
        osdTexture = makeOSD()
        osdStart = CACurrentMediaTime()
        if !store.enabled { setPower(true) }
        else if store.gpuLevel > 0 { store.gpuLevel = 0; rebuild() }
    }

    func degauss() {
        guard store.enabled else { return }
        degaussStart = CACurrentMediaTime()
        haptic(.levelChange)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { haptic(.generic) }
    }

    func toggleRecording() {
        if let rec = recorder {
            recorder = nil
            store.recording = false
            rebuild()
            rec.finish { [weak self] url in
                if let url {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } else {
                    self?.store.problem = "The demo recording didn't save. Make sure the effect was on while recording."
                }
            }
            return
        }
        if !store.enabled { setPower(true) }
        let f = (screens.first?.screen ?? NSScreen.screens[0]).frame
        guard let rec = Recorder(aspect: f.width / f.height) else {
            store.problem = "Couldn't start recording to your Movies folder."
            return
        }
        recorder = rec
        store.recording = true
        haptic(.levelChange)
        rebuild()
    }
    func setBatterySaver(_ on: Bool) { store.batterySaver = on; rebuild() }

    // TV store wall
    func toggleWall() { store.wallActive ? exitWall() : enterWall() }

    func enterWall() {
        if !store.enabled { setPower(true) }
        store.wallActive = true
        staticStart = CACurrentMediaTime()
        wallLastInput = CACurrentMediaTime()
        remote.hide()
        screens.forEach { $0.setInteractive(true) }
        NSApp.activate(ignoringOtherApps: true)
        let m = NSEvent.mouseLocation
        (screens.first { $0.screen.frame.contains(m) } ?? screens.first)?.window.makeKeyAndOrderFront(nil)
    }

    func exitWall() {
        guard store.wallActive else { return }
        store.wallActive = false
        staticStart = CACurrentMediaTime()
        screens.forEach { $0.setInteractive(false) }
    }

    func wallClick() {
        guard store.wallActive else { return }
        let m = NSEvent.mouseLocation
        guard let s = NSScreen.screens.first(where: { $0.frame.contains(m) }) else { return }
        let f = s.frame
        let x = (m.x - f.minX) / f.width, y = 1 - (m.y - f.minY) / f.height
        let idx = min(Int(y * 3), 2) * 4 + min(Int(x * 4), 3)
        haptic(.levelChange)
        exitWall()
        if idx == 11 { setPower(false) } else { store.mode = -1; setMode(idx) }
    }

    // MARK: Safety

    func setAsleep(_ asleep: Bool) {
        Watchdog.paused = asleep
        guard systemAsleep != asleep else { return }
        systemAsleep = asleep
        if asleep { exitWall(); rebuild() } else { scheduleRebuild(after: 1.0) }
    }

    /// Something is badly wrong: remove every overlay immediately and turn the effect off.
    func emergency(_ reason: String) {
        guard !screens.isEmpty || store.enabled || store.saverActive else { return }
        NSLog("CRT emergency: \(reason)")
        screens.forEach { $0.stop() }
        screens = []
        poweringOff = false
        store.enabled = false
        store.saverActive = false
        store.wallActive = false
        saverLevel = 0
        store.problem = reason
        generation += 1
        NSSound.beep()
        remote.show(pinned: true)
    }

    /// Capture broke. Hide immediately, retry a couple of times, then give up safely.
    func captureFailed(_ why: String) {
        screens.forEach { $0.window.alphaValue = 0 }
        let now = CACurrentMediaTime()
        failures = failures.filter { now - $0 < 60 } + [now]
        if failures.count >= 3 {
            emergency("Screen capture kept failing (\(why)), so CRT turned itself off.")
        } else {
            scheduleRebuild(after: 1.5)
        }
    }

    var lastRebuild: CFTimeInterval = 0

    func checkHealth() {
        let now = CACurrentMediaTime()
        let lastInput = now - idleSeconds(types: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel])
        var worstGPU = 0.0
        for s in screens where !s.dead {
            let (cb, fr) = s.times()
            if fr == 0 && now - s.createdAt > 4 { captureFailed("no frames from capture"); return }
            if fr > 0 && now - max(cb, fr) > 3 && lastInput > max(cb, fr) + 0.3 && now - lastInput < 2.5 {
                captureFailed("capture stalled"); return
            }
            worstGPU = max(worstGPU, s.gpuMS)
        }
        let budget = 1000.0 / Double(fps) * 0.5
        if !screens.isEmpty && !poweringOff && worstGPU > budget && now - lastRebuild > 3 {
            store.gpuLevel += 1
            if store.gpuLevel >= 3 {
                store.gpuLevel = 0
                emergency("This channel was too heavy for the GPU, so CRT turned itself off. Try a lighter one.")
            } else {
                NSLog("CRT: GPU %.1f ms > %.1f ms budget, dropping to level \(store.gpuLevel)", worstGPU, budget)
                rebuild()
            }
        }
    }

    // MARK: Lifecycle

    static func isOnBattery() -> Bool {
        guard let snap = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(snap)?.takeRetainedValue() as String? else { return false }
        return type == kIOPSBatteryPowerValue
    }

    func idleSeconds(types: [CGEventType] = [.mouseMoved, .keyDown, .leftMouseDown, .rightMouseDown,
                                             .scrollWheel, .flagsChanged, .leftMouseDragged]) -> Double {
        types.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 0
    }

    var tickCount = 0
    func tick() {
        tickCount += 1
        let now = CACurrentMediaTime()
        let idle = idleSeconds()
        if store.saverActive {
            if idle + 0.3 < now - saverStart && now - saverStart > 1.0 { setSaver(false) }
        } else if store.saverMinutes > 0 && idle > Double(store.saverMinutes * 60) && !systemAsleep && !store.wallActive {
            setSaver(true)
        }
        let target: Float = store.saverActive ? 1 : 0
        saverLevel += (target - saverLevel) * 0.5
        if abs(target - saverLevel) < 0.02 { saverLevel = target }
        if !overlayWanted && saverLevel == 0 && !screens.isEmpty { rebuild() }

        if store.wallActive {                       // safety: never leave the wall grabbing clicks forever
            if idle < 0.5 { wallLastInput = now }
            if now - wallLastInput > 45 { exitWall() }
        }
        if tickCount % 4 == 0 { checkHealth() }
        // Recording: stop at 2:20 (the X/Twitter video limit).
        if let rec = recorder, now - rec.started > 140 { toggleRecording() }
        if tickCount % 40 == 0 {
            let b = Self.isOnBattery()
            if b != onBattery { onBattery = b; rebuild() }
        }
    }

    func setSaver(_ on: Bool) {
        guard on != store.saverActive else { return }
        if on && store.wallActive { exitWall() }
        store.saverActive = on
        saverStart = CACurrentMediaTime()
        if on && screens.isEmpty { rebuild() }
        if on { remote.hide() }
    }

    func scheduleRebuild(after delay: Double) {
        guard !rebuildPending else { return }
        rebuildPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.rebuildPending = false
            self?.rebuild()
        }
    }

    func rebuild() {
        lastRebuild = CACurrentMediaTime()
        generation += 1
        let gen = generation
        screens.forEach { $0.stop() }
        screens = []
        guard overlayWanted else { return }
        let fps = self.fps, recording = recorder != nil
        screens = NSScreen.screens.map { ScreenCRT(screen: $0, fps: fps, scale: renderScale, interactive: store.wallActive) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
                DispatchQueue.main.async {
                    guard let self, gen == self.generation else { return }
                    guard let content else { self.captureFailed("no access to screen (\(error?.localizedDescription ?? "?"))"); return }
                    for s in self.screens { s.startCapture(content: content, fps: fps, recording: recording) }
                }
            }
        }
    }

    // MARK: Hotkeys

    /// ⌃⌥⌘Q: get out right now. Overlays vanish with the process. Next launch starts with the effect off.
    func panicQuit() {
        screens.forEach { $0.window.orderOut(nil) }
        UserDefaults.standard.set("You used the emergency quit, so CRT started with the effect off.", forKey: "lastProblem")
        UserDefaults.standard.synchronize()
        _exit(0)
    }

    func hotKey(_ id: UInt32) {
        switch id {
        case 1: togglePower()
        case 2: channel(1)
        case 3: setSaver(!store.saverActive)
        case 5: toggleWall()
        case 6: remote.toggle()
        case 7: toggleRecording()
        default: break
        }
    }

    func registerHotKeys() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, ev, _ -> OSStatus in
            var hk = EventHotKeyID()
            GetEventParameter(ev, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            if hk.id == 4 { App.shared.panicQuit() }
            let id = hk.id
            DispatchQueue.main.async { App.shared.hotKey(id) }
            return noErr
        }, 1, &spec, nil, nil)
        let mods = UInt32(cmdKey | optionKey | controlKey)
        for (id, key) in [(1, kVK_ANSI_C), (2, kVK_ANSI_M), (3, kVK_ANSI_S), (4, kVK_ANSI_Q), (5, kVK_ANSI_W), (6, kVK_ANSI_R), (7, kVK_ANSI_V)] {
            var ref: EventHotKeyRef?
            RegisterEventHotKey(UInt32(key), mods, EventHotKeyID(signature: 0x43525421, id: UInt32(id)),
                                GetApplicationEventTarget(), 0, &ref)
            hotKeys.append(ref)
        }
    }
}

// MARK: - Entry

if CommandLine.arguments.count > 2 && CommandLine.arguments[1] == "--iconset" {
    exportIconset(CommandLine.arguments[2])
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
app.delegate = App.shared
app.run()
