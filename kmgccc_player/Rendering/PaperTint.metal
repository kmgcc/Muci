//
//  PaperTint.metal
//  myPlayer2
//
//  The Art BK paper and circle tints. The color math is that of the Core Image
//  filters named below, in linear sRGB; input and output are 8-bit pictures.
//

#include <metal_stdlib>
using namespace metal;

struct PaperTintUniforms {
    float4 adjust;      // paper: map alpha, original saturation, boost saturation, boost contrast
                        // circle: saturation, contrast, brightness, alpha
    float4 tone;        // paper: contrast, brightness; z = 1 for a Display P3 input
    float4 scale;       // circle: rgb = rgb * scale + bias
    float4 bias;
};

struct PaperTintOut {
    float4 position [[position]];
};

vertex PaperTintOut paper_tint_vertex(uint id [[vertex_id]]) {
    return { float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1) };
}

constant float3x3 kP3ToSRGB = float3x3(
    float3(1.2249402, -0.0420569, -0.0196376),
    float3(-0.2249402, 1.0420569, -0.0786361),
    float3(0.0, 0.0, 1.0982736));
constant float3x3 kSRGBToP3 = float3x3(
    float3(0.8224620, 0.0331942, 0.0170826),
    float3(0.1775380, 0.9668058, 0.0723974),
    float3(0.0, 0.0, 0.9105199));
constant float3 kLuma = float3(0.2125, 0.7154, 0.0721);

static float3 decodeSRGB(float3 c) {
    return select(pow((c + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045);
}

static float3 encodeSRGB(float3 c) {
    return select(1.055 * pow(c, 1.0 / 2.4) - 0.055, c * 12.92, c <= 0.0031308);
}

// CIColorControls
static float3 colorControls(float3 c, float saturation, float contrast, float brightness) {
    return (mix(float3(dot(c, kLuma)), c, saturation) - 0.5) * contrast + 0.5 + brightness;
}

static float4 readLinear(texture2d<float> source, float4 position, bool isP3) {
    const float4 s = source.read(uint2(position.xy));
    const float3 c = decodeSRGB(s.a > 0 ? s.rgb / s.a : float3(0));
    return float4(isP3 ? kP3ToSRGB * c : c, s.a);
}

static float4 writeP3(float3 c, float alpha) {
    const float a = saturate(alpha);
    return float4(encodeSRGB(saturate(kSRGBToP3 * c)) * a, a);
}

fragment float4 paper_tint_fragment(
    PaperTintOut in [[stage_in]],
    texture2d<float> source [[texture(0)]],
    constant PaperTintUniforms& u [[buffer(0)]],
    constant float4* gradient [[buffer(1)]]     // 256 linear sRGB colors
) {
    const float4 s = readLinear(source, in.position, u.tone.z > 0.5);
    // CIColorMap of the gray picture
    const float gray = colorControls(s.rgb, 0, 1.08, 0).r;
    const float index = clamp(gray, 0.0f, 1.0f) * 255;
    const uint low = uint(index);
    const float3 mapped = mix(gradient[low].rgb, gradient[min(low + 1, 255u)].rgb, index - low);
    // CIColorMatrix alpha, then CISourceOverCompositing on the desaturated original
    const float3 original = colorControls(s.rgb, u.adjust.y, 1.10, 0);
    float3 color = mix(original, mapped, s.a > 0 ? u.adjust.x / (u.adjust.x + 1 - s.a * u.adjust.x) : 0);
    const float alpha = s.a * (u.adjust.x + 1 - s.a * u.adjust.x);
    color = colorControls(color, u.adjust.z, u.adjust.w, 0);
    return writeP3(colorControls(color, 1, u.tone.x, u.tone.y), alpha);
}

fragment float4 circle_tint_fragment(
    PaperTintOut in [[stage_in]],
    texture2d<float> source [[texture(0)]],
    constant PaperTintUniforms& u [[buffer(0)]]
) {
    const float4 s = readLinear(source, in.position, u.tone.z > 0.5);
    const float3 c = colorControls(s.rgb, u.adjust.x, u.adjust.y, u.adjust.z);
    return writeP3(c * u.scale.rgb + u.bias.rgb, s.a * u.adjust.w);
}
