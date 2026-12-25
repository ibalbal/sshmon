#include <metal_stdlib>
using namespace metal;

struct RowTransform {
    float2 viewport;
    float2 rowOffset;
    float2 viewportTranslate;
    float  viewportScale;
    float  _pad;
};

struct GlyphVertex {
    float2 position;
    float2 texCoord;
    float4 color;
    /// x: linear background luminance [0..1]
    /// y: 1.0 if texture RGB is premultiplied sRGB, 0.0 if straight sRGB
    /// z: 1.0 to bypass font stem weight correction (procedural geometric coverage), 0.0 for CoreText glyphs
    float4 styleParams;
};

struct TextCell {
    float2 position;
    float2 size;
    float2 texOrigin;
    float2 texSize;
    float4 color;
    /// x: linear background luminance [0..1]
    /// y: 1.0 if texture RGB is premultiplied sRGB, 0.0 if straight sRGB
    /// z: 1.0 to bypass font stem weight correction (procedural geometric coverage), 0.0 for CoreText glyphs
    float4 styleParams;
};

struct ColorCell {
    float2 position;
    float2 size;
    float4 color;
};

struct GlyphOut {
    float4 position [[position]];
    float2 texCoord;
    float4 color;
    float4 styleParams;
};

constant float2 kQuadCorners[6] = {
    float2(0.0, 0.0),
    float2(1.0, 0.0),
    float2(0.0, 1.0),
    float2(1.0, 0.0),
    float2(1.0, 1.0),
    float2(0.0, 1.0),
};

inline float3 srgb_to_linear(float3 srgb) {
    float3 clamped = clamp(srgb, 0.0, 1.0);
    float3 lo = clamped / 12.92;
    float3 hi = pow(max((clamped + 0.055) / 1.055, float3(0.0)), float3(2.4));
    return select(hi, lo, clamped <= 0.04045);
}

inline float linear_luminance(float3 linearRGB) {
    return clamp(dot(linearRGB, float3(0.2126, 0.7152, 0.0722)), 0.0, 1.0);
}

/// Ghostty / Kitty-style luminance-aware stem weight correction in linear light:
/// Interpolates polarity-tuned perceptual brightness between background and foreground and
/// solves for the exact linear alpha so `.bgra8Unorm_srgb` blending yields crisp light-on-dark
/// stems without haloing and clean dark-on-light text without muddiness.
inline float stem_corrected_linear_alpha(float coverage, float fgLum, float bgLum) {
    if (coverage <= 0.0) {
        return 0.0;
    }
    if (coverage >= 1.0) {
        return 1.0;
    }
    float contrast = fgLum - bgLum;
    if (abs(contrast) < 1e-4) {
        return coverage;
    }
    float gamma = (contrast > 0.0) ? 1.75 : 1.45;
    float invGamma = 1.0 / gamma;
    float pBg = pow(max(bgLum, 0.0), invGamma);
    float pFg = pow(max(fgLum, 0.0), invGamma);
    float pTarget = mix(pBg, pFg, coverage);
    float yTarget = pow(max(pTarget, 0.0), gamma);
    return clamp((yTarget - bgLum) / contrast, 0.0, 1.0);
}

vertex GlyphOut terminal_text_vertex(uint vid [[vertex_id]],
                                     const device GlyphVertex *vertices [[buffer(0)]],
                                     constant RowTransform &transform [[buffer(1)]]) {
    GlyphVertex v = vertices[vid];
    float2 position = (v.position + transform.rowOffset) * transform.viewportScale + transform.viewportTranslate;
    float2 ndc = float2((position.x / transform.viewport.x) * 2.0 - 1.0,
                        (position.y / transform.viewport.y) * 2.0 - 1.0);
    GlyphOut out;
    out.position = float4(ndc, 0.0, 1.0);
    out.texCoord = v.texCoord;
    out.color = v.color;
    out.styleParams = v.styleParams;
    return out;
}

vertex GlyphOut terminal_cell_text_vertex(uint vid [[vertex_id]],
                                          const device TextCell *cells [[buffer(0)]],
                                          constant RowTransform &transform [[buffer(1)]]) {
    uint cellIndex = vid / 6;
    uint cornerIndex = vid % 6;
    TextCell cell = cells[cellIndex];
    float2 corner = kQuadCorners[cornerIndex];
    float2 position = (cell.position + transform.rowOffset + cell.size * corner) * transform.viewportScale + transform.viewportTranslate;
    float2 ndc = float2((position.x / transform.viewport.x) * 2.0 - 1.0,
                        (position.y / transform.viewport.y) * 2.0 - 1.0);
    GlyphOut out;
    out.position = float4(ndc, 0.0, 1.0);
    out.texCoord = cell.texOrigin + cell.texSize * corner;
    out.color = cell.color;
    out.styleParams = cell.styleParams;
    return out;
}

fragment float4 terminal_text_fragment(GlyphOut in [[stage_in]],
                                       texture2d<float> atlas [[texture(0)]],
                                       sampler samp [[sampler(0)]]) {
    float4 tex = atlas.sample(samp, in.texCoord);
    float outA = tex.a * in.color.a;
    if (outA <= 1e-6) {
        return float4(0.0);
    }
    if (in.styleParams.y > 0.5) {
        float invA = tex.a > 1e-5 ? (1.0 / tex.a) : 0.0;
        float3 straightSrgb = clamp(tex.rgb * invA, 0.0, 1.0);
        float3 linearRGB = srgb_to_linear(straightSrgb) * tex.a;
        return float4(linearRGB * in.color.rgb * in.color.a, outA);
    }
    float3 linearRGB = srgb_to_linear(tex.rgb);
    return float4(linearRGB * in.color.rgb * outA, outA);
}

fragment float4 terminal_text_fragment_gray(GlyphOut in [[stage_in]],
                                            texture2d<float> atlas [[texture(0)]],
                                            sampler samp [[sampler(0)]]) {
    float coverage = atlas.sample(samp, in.texCoord).r;
    float alpha;
    if (in.styleParams.z > 0.5) {
        alpha = coverage;
    } else {
        float fgLum = linear_luminance(in.color.rgb);
        float bgLum = clamp(in.styleParams.x, 0.0, 1.0);
        alpha = stem_corrected_linear_alpha(coverage, fgLum, bgLum);
    }
    float finalAlpha = alpha * in.color.a;
    return float4(in.color.rgb * finalAlpha, finalAlpha);
}

struct ColorVertex {
    float2 position;
    float4 color;
};

struct ColorOut {
    float4 position [[position]];
    float4 color;
};

vertex ColorOut terminal_color_vertex(uint vid [[vertex_id]],
                                      const device ColorVertex *vertices [[buffer(0)]],
                                      constant RowTransform &transform [[buffer(1)]]) {
    ColorVertex v = vertices[vid];
    float2 position = (v.position + transform.rowOffset) * transform.viewportScale + transform.viewportTranslate;
    float2 ndc = float2((position.x / transform.viewport.x) * 2.0 - 1.0,
                        (position.y / transform.viewport.y) * 2.0 - 1.0);
    ColorOut out;
    out.position = float4(ndc, 0.0, 1.0);
    out.color = v.color;
    return out;
}

vertex ColorOut terminal_cell_color_vertex(uint vid [[vertex_id]],
                                           const device ColorCell *cells [[buffer(0)]],
                                           constant RowTransform &transform [[buffer(1)]]) {
    uint cellIndex = vid / 6;
    uint cornerIndex = vid % 6;
    ColorCell cell = cells[cellIndex];
    float2 corner = kQuadCorners[cornerIndex];
    float2 position = (cell.position + transform.rowOffset + cell.size * corner) * transform.viewportScale + transform.viewportTranslate;
    float2 ndc = float2((position.x / transform.viewport.x) * 2.0 - 1.0,
                        (position.y / transform.viewport.y) * 2.0 - 1.0);
    ColorOut out;
    out.position = float4(ndc, 0.0, 1.0);
    out.color = cell.color;
    return out;
}

fragment float4 terminal_color_fragment(ColorOut in [[stage_in]]) {
    return in.color;
}
