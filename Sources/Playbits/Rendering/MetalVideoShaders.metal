#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

struct ConvertParams {
    int isFullRange;
    int deband;
};

struct PostParams {
    float2 dstSize;
    float2 scale;
    float sharpening;
    float vibrance;
    float contrast;
    float brightness;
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

static inline float3 ycbcrToRGB(float y, float2 cbcr, int isFullRange) {
    // BT.709 matrix (standard for 720p/1080p HD console streams)
    float yVal = isFullRange != 0 ? y : (y - 16.0 / 255.0) * (255.0 / 219.0);
    float2 uv = cbcr - float2(0.5, 0.5);
    if (isFullRange == 0) {
        uv *= (255.0 / 224.0);
    }
    float r = yVal + 1.5748 * uv.y;
    float g = yVal - 0.1873 * uv.x - 0.4681 * uv.y;
    float b = yVal + 1.8556 * uv.x;
    return clamp(float3(r, g, b), 0.0, 1.0);
}

static inline float3 sampleNV12(
    texture2d<float> yTex,
    texture2d<float> cbcrTex,
    sampler s,
    float2 uv,
    int isFullRange
) {
    float y = yTex.sample(s, uv).r;
    float2 cbcr = cbcrTex.sample(s, uv).rg;
    return ycbcrToRGB(y, cbcr, isFullRange);
}

// Pass 1a: NV12 -> RGBA with optional subtle H.264 debanding
fragment float4 nv12ToRGBAFragment(
    VertexOut in [[stage_in]],
    texture2d<float> yTex [[texture(0)]],
    texture2d<float> cbcrTex [[texture(1)]],
    constant ConvertParams &params [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float3 col = sampleNV12(yTex, cbcrTex, s, in.uv, params.isFullRange);

    if (params.deband != 0) {
        float2 srcSize = float2(yTex.get_width(), yTex.get_height());
        float2 texel = 1.0 / srcSize;
        float hash = fract(sin(dot(in.uv * srcSize, float2(12.9898, 78.233))) * 43758.5453);
        float angle = hash * 6.2831853;
        float radius = 2.0 + hash * 4.0;
        float2 dir = float2(cos(angle), sin(angle)) * radius * texel;
        float2 perp = float2(-dir.y, dir.x);

        float3 s1 = sampleNV12(yTex, cbcrTex, s, in.uv + dir, params.isFullRange);
        float3 s2 = sampleNV12(yTex, cbcrTex, s, in.uv - dir, params.isFullRange);
        float3 s3 = sampleNV12(yTex, cbcrTex, s, in.uv + perp, params.isFullRange);
        float3 s4 = sampleNV12(yTex, cbcrTex, s, in.uv - perp, params.isFullRange);

        float3 avg = (s1 + s2 + s3 + s4) * 0.25;
        float3 diff = abs(col - avg);
        float maxDiff = max(diff.r, max(diff.g, diff.b));
        float threshold = 10.0 / 255.0;
        float blend = 1.0 - smoothstep(threshold * 0.4, threshold, maxDiff);
        float3 dither = float3((hash - 0.5) / 255.0);
        col = mix(col, avg + dither, blend * 0.75);
    }

    return float4(col, 1.0);
}

// Pass 1b: BGRA passthrough with optional debanding
fragment float4 bgraToRGBAFragment(
    VertexOut in [[stage_in]],
    texture2d<float> bgraTex [[texture(0)]],
    constant ConvertParams &params [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float3 col = bgraTex.sample(s, in.uv).rgb;
    return float4(col, 1.0);
}

// Pass 2: Aspect-fitted present + AMD FidelityFX CAS Sharpening + Vibrance / Contrast / Brightness
fragment float4 postProcessFragment(
    VertexOut in [[stage_in]],
    texture2d<float> srcTex [[texture(0)]],
    constant PostParams &params [[buffer(0)]]
) {
    // Letterbox / pillarbox aspect ratio fit
    float2 uv = (in.uv - 0.5) / params.scale + 0.5;
    if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
        return float4(0.0, 0.0, 0.0, 1.0);
    }

    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float3 c = srcTex.sample(s, uv).rgb;

    if (params.sharpening > 0.001) {
        float2 texel = 1.0 / float2(srcTex.get_width(), srcTex.get_height());
        float3 n = srcTex.sample(s, uv + float2(0.0, -texel.y)).rgb;
        float3 sTap = srcTex.sample(s, uv + float2(0.0, texel.y)).rgb;
        float3 e = srcTex.sample(s, uv + float2(texel.x, 0.0)).rgb;
        float3 w = srcTex.sample(s, uv + float2(-texel.x, 0.0)).rgb;

        float3 mn = min(c, min(min(n, sTap), min(e, w)));
        float3 mx = max(c, max(max(n, sTap), max(e, w)));

        float3 amp = clamp(min(mn, 1.0 - mx) / max(mx, float3(1e-5)), 0.0, 1.0);
        amp = sqrt(amp);

        float peak = mix(-0.125, -0.2, clamp(params.sharpening, 0.0, 1.0));
        float3 weight = amp * peak * params.sharpening;
        c = clamp((c + (n + sTap + e + w) * weight) / (1.0 + 4.0 * weight), 0.0, 1.0);
    }

    // Contrast & Brightness
    c = clamp((c - 0.5) * params.contrast + 0.5 + params.brightness, 0.0, 1.0);

    // Smart Vibrance
    if (abs(params.vibrance) > 0.001) {
        float avg = (c.r + c.g + c.b) / 3.0;
        float mx = max(c.r, max(c.g, c.b));
        float sat = mx - avg;
        float amount = params.vibrance * (1.0 - sat * 2.0);
        c = mix(float3(avg), c, 1.0 + amount);
    }

    return float4(clamp(c, 0.0, 1.0), 1.0);
}
