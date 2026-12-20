#include <metal_stdlib>
using namespace metal;

constant bool kEnableDeband     [[function_constant(0)]];
constant bool kEnableRCAS       [[function_constant(1)]];
constant bool kEnableColorGrade [[function_constant(2)]];

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

struct ConvertParams {
    int isFullRange;       // 0 = video range (16..235), 1 = full range (0..255)
    int colorMatrix;       // 0 = BT.709, 1 = BT.601, 2 = BT.2020
    int chromaSiting;      // 1 = MPEG-2 / H.264 left-aligned 4:2:0 chroma
    uint frameIndex;       // animated temporal dither seed
    float debandStrength;  // 0.0 ... 1.0 (0 = off)
    float debandThreshold; // 0.005 ... 0.08
    float2 pad;
};

struct EasuParams {
    float2 srcSize;
    float2 dstSize;
};

struct PostParams {
    float2 srcSize;
    float2 dstSize;
    float2 viewportOrigin;
    float2 viewportSize;
    float sharpening;       // 0.0 ... 1.0 (5-tap AMD FidelityFX RCAS)
    float vibrance;         // -0.5 ... 1.0
    float contrast;         // 0.5 ... 1.5
    float brightness;       // -0.25 ... 0.25
    uint frameIndex;
    uint isExact1To1;
    uint2 pad;
};

vertex VertexOut fullscreenVertex(uint vid [[vertex_id]]) {
    constexpr float2 positions[3] = {
        float2(-1.0, -1.0),
        float2( 3.0, -1.0),
        float2(-1.0,  3.0)
    };
    VertexOut out;
    float2 pos = positions[vid];
    out.position = float4(pos, 0.0, 1.0);
    out.uv = float2(pos.x * 0.5 + 0.5, 1.0 - (pos.y * 0.5 + 0.5));
    return out;
}

// Interleaved Gradient Noise (temporally animated via frameIndex)
static inline half ignNoise(float2 pos, uint frame) {
    float2 p = pos + float(frame & 63u) * float2(5.588238, 5.588238);
    return half(fract(52.9829189 * fract(dot(p, float2(0.06711056, 0.00583715)))));
}

static inline half3 ycbcrToRGB(half y, half2 cbcr, int isFullRange, int colorMatrix) {
    half yVal = isFullRange != 0 ? y : (y - half(16.0 / 255.0)) * half(255.0 / 219.0);
    half2 uv = cbcr - half2(0.5h, 0.5h);
    if (isFullRange == 0) {
        uv *= half(255.0 / 224.0);
    }

    half r, g, b;
    if (colorMatrix == 1) {
        // BT.601
        r = yVal + 1.4020h * uv.y;
        g = yVal - 0.344136h * uv.x - 0.714136h * uv.y;
        b = yVal + 1.7720h * uv.x;
    } else if (colorMatrix == 2) {
        // BT.2020 (NCL)
        r = yVal + 1.4746h * uv.y;
        g = yVal - 0.164553h * uv.x - 0.571353h * uv.y;
        b = yVal + 1.8814h * uv.x;
    } else {
        // BT.709 (default HD)
        r = yVal + 1.5748h * uv.y;
        g = yVal - 0.187324h * uv.x - 0.468124h * uv.y;
        b = yVal + 1.8556h * uv.x;
    }
    return clamp(half3(r, g, b), 0.0h, 1.0h);
}

static inline half3 sampleNV12(
    texture2d<half> yTex,
    texture2d<half> cbcrTex,
    sampler s,
    float2 uv,
    float chromaOffsetX,
    int isFullRange,
    int colorMatrix
) {
    half y = yTex.sample(s, uv).r;
    half2 cbcr = cbcrTex.sample(s, float2(uv.x + chromaOffsetX, uv.y)).rg;
    return ycbcrToRGB(y, cbcr, isFullRange, colorMatrix);
}

// Pass 1a: NV12 / P010 -> RGB10A2 (source resolution) with chroma siting fix
//          and lightweight temporally-dithered edge-preserving debanding
fragment half4 nv12ToRGBAFragment(
    VertexOut in [[stage_in]],
    texture2d<half> yTex [[texture(0)]],
    texture2d<half> cbcrTex [[texture(1)]],
    constant ConvertParams &params [[buffer(0)]]
) {
    constexpr sampler sLinear(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float chromaOffsetX = params.chromaSiting != 0 ? (0.25 / max(float(cbcrTex.get_width()), 1.0)) : 0.0;
    half3 col = sampleNV12(yTex, cbcrTex, sLinear, in.uv, chromaOffsetX, params.isFullRange, params.colorMatrix);

    // Run debanding at source resolution (~3x fewer pixels than Retina) with tight edge protection
    if (kEnableDeband && params.debandStrength > 0.001) {
        float2 texel = 1.0 / float2(yTex.get_width(), yTex.get_height());
        half h = ignNoise(in.position.xy, params.frameIndex);
        float angle = float(h) * 6.2831853;
        float radius = 1.5 + float(h) * 2.5;
        float2 dir = float2(cos(angle), sin(angle)) * radius * texel;
        float2 perp = float2(-dir.y, dir.x);

        half3 d1 = sampleNV12(yTex, cbcrTex, sLinear, in.uv + dir,  chromaOffsetX, params.isFullRange, params.colorMatrix);
        half3 d2 = sampleNV12(yTex, cbcrTex, sLinear, in.uv - dir,  chromaOffsetX, params.isFullRange, params.colorMatrix);
        half3 d3 = sampleNV12(yTex, cbcrTex, sLinear, in.uv + perp, chromaOffsetX, params.isFullRange, params.colorMatrix);
        half3 d4 = sampleNV12(yTex, cbcrTex, sLinear, in.uv - perp, chromaOffsetX, params.isFullRange, params.colorMatrix);

        half3 avg = (d1 + d2 + d3 + d4) * 0.25h;
        half3 diff = abs(col - avg);
        half maxDiff = max(diff.r, max(diff.g, diff.b));
        half thresh = half(max(params.debandThreshold, 0.002));
        half blend = 1.0h - smoothstep(thresh * 0.35h, thresh, maxDiff);
        col = mix(col, avg, blend * half(clamp(params.debandStrength, 0.0, 1.0)));
    }

    return half4(col, 1.0h);
}

// Pass 1b: BGRA -> RGB10A2 with optional source-resolution temporal debanding
fragment half4 bgraToRGBAFragment(
    VertexOut in [[stage_in]],
    texture2d<half> bgraTex [[texture(0)]],
    constant ConvertParams &params [[buffer(0)]]
) {
    constexpr sampler sLinear(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    half3 col = clamp(bgraTex.sample(sLinear, in.uv).rgb, 0.0h, 1.0h);

    if (kEnableDeband && params.debandStrength > 0.001) {
        float2 texel = 1.0 / float2(bgraTex.get_width(), bgraTex.get_height());
        half h = ignNoise(in.position.xy, params.frameIndex);
        float angle = float(h) * 6.2831853;
        float radius = 1.5 + float(h) * 2.5;
        float2 dir = float2(cos(angle), sin(angle)) * radius * texel;
        float2 perp = float2(-dir.y, dir.x);

        half3 d1 = bgraTex.sample(sLinear, in.uv + dir).rgb;
        half3 d2 = bgraTex.sample(sLinear, in.uv - dir).rgb;
        half3 d3 = bgraTex.sample(sLinear, in.uv + perp).rgb;
        half3 d4 = bgraTex.sample(sLinear, in.uv - perp).rgb;

        half3 avg = (d1 + d2 + d3 + d4) * 0.25h;
        half3 diff = abs(col - avg);
        half maxDiff = max(diff.r, max(diff.g, diff.b));
        half thresh = half(max(params.debandThreshold, 0.002));
        half blend = 1.0h - smoothstep(thresh * 0.35h, thresh, maxDiff);
        col = mix(col, avg, blend * half(clamp(params.debandStrength, 0.0, 1.0)));
    }

    return half4(col, 1.0h);
}

// ============================================================================
// Pass 2 (FSR 1.0): FP16 AMD FidelityFX EASU (Edge-Adaptive Spatial Upsampling)
// 12-tap directional Lanczos2 compute kernel in FP16 for 2x Apple Silicon throughput
// ============================================================================

static inline half fsrLuma(half3 c) {
    return c.g * 0.5h + (c.r + c.b) * 0.25h;
}

static inline void fsrEasuSet(
    thread half2 &dir,
    thread half &len,
    half2 pp,
    bool biS, bool biT, bool biU, bool biV,
    half lA, half lB, half lC, half lD, half lE
) {
    half w = 0.0h;
    if (biS) w = (1.0h - pp.x) * (1.0h - pp.y);
    if (biT) w = pp.x * (1.0h - pp.y);
    if (biU) w = (1.0h - pp.x) * pp.y;
    if (biV) w = pp.x * pp.y;

    half dc = lD - lC;
    half cb = lC - lB;
    half lenX = max(abs(dc), abs(cb));
    lenX = lenX > 1e-4h ? (1.0h / lenX) : 0.0h;
    half dirX = lD - lB;
    dir.x += dirX * w;
    lenX = clamp(abs(dirX) * lenX, 0.0h, 1.0h);
    lenX *= lenX;
    len += lenX * w;

    half ec = lE - lC;
    half ca = lC - lA;
    half lenY = max(abs(ec), abs(ca));
    lenY = lenY > 1e-4h ? (1.0h / lenY) : 0.0h;
    half dirY = lE - lA;
    dir.y += dirY * w;
    lenY = clamp(abs(dirY) * lenY, 0.0h, 1.0h);
    lenY *= lenY;
    len += lenY * w;
}

static inline void fsrEasuTap(
    thread half3 &aC,
    thread half &aW,
    half2 off,
    half2 dir,
    half2 len,
    half lob,
    half clp,
    half3 c
) {
    half2 v;
    v.x = (off.x * dir.x) + (off.y * dir.y);
    v.y = (off.x * (-dir.y)) + (off.y * dir.x);
    v *= len;
    half d2 = min(dot(v, v), clp);
    half wB = half(2.0 / 5.0) * d2 - 1.0h;
    half wA = lob * d2 - 1.0h;
    wB *= wB;
    wA *= wA;
    wB = half(25.0 / 16.0) * wB - half(9.0 / 16.0);
    half w = wB * wA;
    aC += c * w;
    aW += w;
}

static inline half3 fetchClamped(texture2d<half, access::read> tex, int2 coord, int2 maxCoord) {
    return tex.read(uint2(clamp(coord, int2(0), maxCoord))).rgb;
}

kernel void fsrEasuCompute(
    texture2d<half, access::read> srcTex [[texture(0)]],
    texture2d<half, access::write> dstTex [[texture(1)]],
    constant EasuParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint dstW = dstTex.get_width();
    uint dstH = dstTex.get_height();
    if (gid.x >= dstW || gid.y >= dstH) {
        return;
    }

    int2 maxCoord = int2(int(srcTex.get_width()) - 1, int(srcTex.get_height()) - 1);

    // Keep pixel mapping in FP32 for exact subpixel alignment
    float2 pp = (float2(gid) + 0.5) * (params.srcSize / params.dstSize) - 0.5;
    float2 fp = floor(pp);
    half2 f = half2(pp - fp);
    int2 base = int2(fp);

    half3 b  = fetchClamped(srcTex, base + int2( 0, -1), maxCoord);
    half3 c  = fetchClamped(srcTex, base + int2( 1, -1), maxCoord);
    half3 e  = fetchClamped(srcTex, base + int2(-1,  0), maxCoord);
    half3 fC = fetchClamped(srcTex, base + int2( 0,  0), maxCoord);
    half3 g  = fetchClamped(srcTex, base + int2( 1,  0), maxCoord);
    half3 h  = fetchClamped(srcTex, base + int2( 2,  0), maxCoord);
    half3 i  = fetchClamped(srcTex, base + int2(-1,  1), maxCoord);
    half3 j  = fetchClamped(srcTex, base + int2( 0,  1), maxCoord);
    half3 k  = fetchClamped(srcTex, base + int2( 1,  1), maxCoord);
    half3 l  = fetchClamped(srcTex, base + int2( 2,  1), maxCoord);
    half3 n  = fetchClamped(srcTex, base + int2( 0,  2), maxCoord);
    half3 o  = fetchClamped(srcTex, base + int2( 1,  2), maxCoord);

    half bL = fsrLuma(b);
    half cL = fsrLuma(c);
    half eL = fsrLuma(e);
    half fL = fsrLuma(fC);
    half gL = fsrLuma(g);
    half hL = fsrLuma(h);
    half iL = fsrLuma(i);
    half jL = fsrLuma(j);
    half kL = fsrLuma(k);
    half lL = fsrLuma(l);
    half nL = fsrLuma(n);
    half oL = fsrLuma(o);

    half2 dir = half2(0.0h);
    half len = 0.0h;
    fsrEasuSet(dir, len, f, true,  false, false, false, bL, eL, fL, gL, jL);
    fsrEasuSet(dir, len, f, false, true,  false, false, cL, fL, gL, hL, kL);
    fsrEasuSet(dir, len, f, false, false, true,  false, fL, iL, jL, kL, nL);
    fsrEasuSet(dir, len, f, false, false, false, true,  gL, jL, kL, lL, oL);

    half2 dir2 = dir * dir;
    half dirR = dir2.x + dir2.y;
    bool zro = dirR < half(1.0 / 32768.0);
    dirR = zro ? 1.0h : rsqrt(dirR);
    dir = zro ? half2(1.0h, 0.0h) : (dir * dirR);

    len = len * 0.5h;
    len *= len;

    half stretch = (dir.x * dir.x + dir.y * dir.y) / max(abs(dir.x), abs(dir.y));
    half2 len2 = half2(1.0h + (stretch - 1.0h) * len, 1.0h - 0.5h * len);
    half lob = 0.5h + (half(0.21) - 0.5h) * len;
    half clp = 1.0h / lob;

    half3 min4 = min(min(fC, g), min(j, k));
    half3 max4 = max(max(fC, g), max(j, k));

    half3 aC = half3(0.0h);
    half aW = 0.0h;
    fsrEasuTap(aC, aW, half2( 0.0h, -1.0h) - f, dir, len2, lob, clp, b);
    fsrEasuTap(aC, aW, half2( 1.0h, -1.0h) - f, dir, len2, lob, clp, c);
    fsrEasuTap(aC, aW, half2(-1.0h,  0.0h) - f, dir, len2, lob, clp, e);
    fsrEasuTap(aC, aW, half2( 0.0h,  0.0h) - f, dir, len2, lob, clp, fC);
    fsrEasuTap(aC, aW, half2( 1.0h,  0.0h) - f, dir, len2, lob, clp, g);
    fsrEasuTap(aC, aW, half2( 2.0h,  0.0h) - f, dir, len2, lob, clp, h);
    fsrEasuTap(aC, aW, half2(-1.0h,  1.0h) - f, dir, len2, lob, clp, i);
    fsrEasuTap(aC, aW, half2( 0.0h,  1.0h) - f, dir, len2, lob, clp, j);
    fsrEasuTap(aC, aW, half2( 1.0h,  1.0h) - f, dir, len2, lob, clp, k);
    fsrEasuTap(aC, aW, half2( 2.0h,  1.0h) - f, dir, len2, lob, clp, l);
    fsrEasuTap(aC, aW, half2( 0.0h,  2.0h) - f, dir, len2, lob, clp, n);
    fsrEasuTap(aC, aW, half2( 1.0h,  2.0h) - f, dir, len2, lob, clp, o);

    half3 col = clamp(aC / max(aW, 1e-4h), min4, max4);
    dstTex.write(half4(col, 1.0h), gid);
}

// ============================================================================
// Pass 3: Exact 1:1 Present + FP16 5-Tap Linear-Light AMD RCAS
//         + Color Grading + Triangular Output Dither
// ============================================================================

static inline half3 sampleSrc(
    texture2d<half> srcTex,
    sampler s,
    float2 uv,
    int2 px,
    int2 maxPx,
    uint isExact1To1
) {
    if (isExact1To1 != 0) {
        return srcTex.read(uint2(clamp(px, int2(0), maxPx))).rgb;
    }
    return srcTex.sample(s, uv).rgb;
}

fragment half4 postProcessFragment(
    VertexOut in [[stage_in]],
    texture2d<half> srcTex [[texture(0)]],
    constant PostParams &params [[buffer(0)]]
) {
    float2 fragPx = in.position.xy;
    float2 localPx = fragPx - params.viewportOrigin;
    if (localPx.x < 0.0 || localPx.y < 0.0 ||
        localPx.x >= params.viewportSize.x || localPx.y >= params.viewportSize.y) {
        return half4(0.0h, 0.0h, 0.0h, 1.0h);
    }

    constexpr sampler sLinear(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 uv = localPx / params.viewportSize;
    int2 maxPx = int2(int(srcTex.get_width()) - 1, int(srcTex.get_height()) - 1);
    int2 centerPx = int2(floor(localPx));
    float2 texel = 1.0 / params.srcSize;

    half3 c = sampleSrc(srcTex, sLinear, uv, centerPx, maxPx, params.isExact1To1);

    // 1. Official 5-tap AMD FidelityFX RCAS in FP16 approximate linear light (gamma 2.0)
    if (kEnableRCAS && params.sharpening > 0.001) {
        half3 n  = sampleSrc(srcTex, sLinear, uv + float2( 0.0, -texel.y), centerPx + int2( 0, -1), maxPx, params.isExact1To1);
        half3 sT = sampleSrc(srcTex, sLinear, uv + float2( 0.0,  texel.y), centerPx + int2( 0,  1), maxPx, params.isExact1To1);
        half3 e  = sampleSrc(srcTex, sLinear, uv + float2( texel.x,  0.0), centerPx + int2( 1,  0), maxPx, params.isExact1To1);
        half3 w  = sampleSrc(srcTex, sLinear, uv + float2(-texel.x,  0.0), centerPx + int2(-1,  0), maxPx, params.isExact1To1);

        half3 cL = c * c;
        half3 nL = n * n;
        half3 sL = sT * sT;
        half3 eL = e * e;
        half3 wL = w * w;

        half3 mn = min(cL, min(min(nL, sL), min(eL, wL)));
        half3 mx = max(cL, max(max(nL, sL), max(eL, wL)));

        // Luma-based noise attenuation so H.264/HEVC blockiness isn't amplified
        half cY = fsrLuma(cL);
        half nY = fsrLuma(nL);
        half sY = fsrLuma(sL);
        half eY = fsrLuma(eL);
        half wY = fsrLuma(wL);

        half nz = 0.25h * (nY + sY + eY + wY) - cY;
        half range = max(max(nY, sY), max(max(eY, wY), cY)) - min(min(nY, sY), min(min(eY, wY), cY));
        nz = clamp(abs(nz) / max(range, 1e-4h), 0.0h, 1.0h);
        half noiseAtten = 1.0h - 0.5h * nz;

        half3 hitMin = mn / max(4.0h * mx, half3(1e-4h));
        half3 hitMax = (1.0h - mx) / min(4.0h * mn - 4.0h, half3(-1e-4h));
        half3 lobe3 = max(-hitMin, hitMax);
        half lobe = clamp(max(lobe3.r, max(lobe3.g, lobe3.b)), -0.1875h, 0.0h);

        half wTap = lobe * half(clamp(params.sharpening, 0.0, 1.0)) * noiseAtten;
        half3 sharpenedL = (cL + wTap * (nL + sL + eL + wL)) / (1.0h + 4.0h * wTap);
        c = sqrt(clamp(sharpenedL, 0.0h, 1.0h));
    }

    // 2. Contrast, Brightness & Smart Vibrance (compiled out completely when neutral)
    if (kEnableColorGrade) {
        c = clamp((c - 0.5h) * half(params.contrast) + 0.5h + half(params.brightness), 0.0h, 1.0h);

        if (abs(params.vibrance) > 0.001) {
            half avg = (c.r + c.g + c.b) * half(1.0 / 3.0);
            half mx = max(c.r, max(c.g, c.b));
            half sat = mx - avg;
            half amount = half(params.vibrance) * (1.0h - sat * 2.0h);
            c = mix(half3(avg), c, 1.0h + amount);
        }
    }

    // 4. Triangular-PDF 1-LSB temporal dither before 8-bit drawable output
    half n1 = ignNoise(fragPx, params.frameIndex);
    half n2 = ignNoise(fragPx + float2(17.0, 31.0), params.frameIndex + 1u);
    half dither = (n1 + n2 - 1.0h) * half(1.0 / 255.0);
    c = clamp(c + dither, 0.0h, 1.0h);

    return half4(c, 1.0h);
}
