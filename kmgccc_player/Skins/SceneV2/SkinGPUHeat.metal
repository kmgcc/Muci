// `heat` on a `render: "gpu"` layer: hot air between the camera and the scene.
//
// Light through turbulence is tilted first and then spread. The field pass draws both as smooth
// maps on a small texture: how far each point bends, and how wide it blurs. Bending is a few large
// swells of gradient noise that rise and change shape. Blurring comes in patches of rising air:
// what stands still goes out of focus as a patch's steep upper edge reaches it and clears as the
// patch moves on. A patch fades out by a shrinking blur radius, never by mixing the sharp picture
// with the blurred one.
//
// The blur reads a pyramid of the surface: half its size, then each level half the one before,
// every step low-passed so thin strokes leave no steps in the small levels. The last pass reads
// the surface at the bent position. A pixel outside every patch costs one read; inside one, the
// two levels nearest its own radius are enlarged with a cubic B-spline and blended, eight reads
// whatever the radius. Radii of a few pixels are gathered from the surface itself.

#include <metal_stdlib>
using namespace metal;

struct SkinHeatOut {
    float4 position [[position]];
    float2 uv;
};

struct SkinGPUHeatPass {
    float2 origin;      // layer point at the surface's top-left corner
    float2 extent;      // the surface's size in points
    float2 surface;     // the surface's size in pixels
    float pointScale;   // surface pixels per point
    float distortion;   // furthest bend, points
    float size;         // one swell, points
    float detail;       // share of the finer octave
    float boil;         // the noise's third coordinate
    float rise;         // how far the turbulence has risen, in its own cells
    float blur;         // blur reach at a patch's centre, points
    float patchSize;    // points
    float coverage;     // share of the picture inside patches
    float softness;     // how wide a patch's edge is, 0 to 1
    float change;       // the patches' third noise coordinate
    float front;        // how steep a patch's upper edge is, 0 to 1
    float blurRise;     // how far the patches have risen, in their own cells
    float levels;       // pyramid levels drawn this frame
};

static uint3 skinHeatHash(uint3 v) {
    v = v * 1664525u + 1013904223u;
    v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
    v ^= v >> 16u;
    v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
    return v;
}

static int skinHeatWrap(int v, int period) {
    v %= period;
    return v < 0 ? v + period : v;
}

/// Two independent gradient noises, roughly -1 to 1 each, repeating every `period` cells along y
/// and z. The host wraps how far the air has risen and changed at 64 and 256 cells, so positions
/// stay small enough for floats however long and fast it runs; every scale below keeps a whole
/// number of cells in both.
static float2 skinHeatNoise(float3 p, int salt, int2 period) {
    int3 cell = int3(floor(p));
    float3 f = p - floor(p);
    float3 w = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    float2 sum = float2(0);
    for (int index = 0; index < 8; index++) {
        int3 corner = int3(index & 1, (index >> 1) & 1, (index >> 2) & 1);
        int3 at = cell + corner;
        at.y = skinHeatWrap(at.y, period.x);
        at.z = skinHeatWrap(at.z, period.y);
        uint3 h = skinHeatHash(uint3(at + salt));
        float3 a = float3(h) * (2.0 / 4294967296.0) - 1.0;
        float3 b = float3(skinHeatHash(h)) * (2.0 / 4294967296.0) - 1.0;
        float3 offset = f - float3(corner);
        float3 share = mix(1.0 - w, w, float3(corner));
        sum += share.x * share.y * share.z * float2(dot(a, offset), dot(b, offset));
    }
    return sum * 1.6;
}

/// Single-channel variant of `skinHeatNoise` for scalar fields (`gust`, `skinHeatAir`), skipping
/// the second hash & dot product while matching `skinHeatNoise(...).x` bit-for-bit.
static float skinHeatNoise1(float3 p, int salt, int2 period) {
    int3 cell = int3(floor(p));
    float3 f = p - floor(p);
    float3 w = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    float sum = 0.0;
    for (int index = 0; index < 8; index++) {
        int3 corner = int3(index & 1, (index >> 1) & 1, (index >> 2) & 1);
        int3 at = cell + corner;
        at.y = skinHeatWrap(at.y, period.x);
        at.z = skinHeatWrap(at.z, period.y);
        uint3 h = skinHeatHash(uint3(at + salt));
        float3 a = float3(h) * (2.0 / 4294967296.0) - 1.0;
        float3 offset = f - float3(corner);
        float3 share = mix(1.0 - w, w, float3(corner));
        sum += share.x * share.y * share.z * dot(a, offset);
    }
    return sum * 1.6;
}

/// The air the patches are cut from: pockets of one size and, in the share `fine`, some half as
/// large.
static float skinHeatAir(float2 q, float z, float fine) {
    float air = skinHeatNoise1(float3(q, z), 131, int2(64, 256));
    if (fine > 0.001) { air += fine * skinHeatNoise1(float3(q * 2.125 + 3.7, 1.5 * z), 173, int2(136, 384)); }
    return air;
}

/// How far a point is inside a blurred patch, 0 to 1. The air rises as one and changes shape
/// slowly on the way, so a patch travels instead of coming and going in place.
static float skinHeatPatches(float2 point, constant SkinGPUHeatPass &pass) {
    float2 q = float2(point.x, point.y * 1.15) / pass.patchSize + float2(0, pass.blurRise);
    q += 0.25 * skinHeatNoise(float3(q * 0.875, 0.75 * pass.change), 91, int2(56, 192));
    // Wide edges need round pockets: small ones would end inside them.
    float fine = mix(0.45, 0.0, pass.softness);
    float air = skinHeatAir(q, pass.change, fine);
    // Hotter air runs ahead of the rest, which steepens the upper edge and trails the lower one.
    if (pass.front > 0.0) {
        air = skinHeatAir(q + float2(0, 0.45 * pass.front * clamp(air, -0.6, 0.6)), pass.change, fine);
    }
    // In the noise's own spread. Half strength falls where the given share of the area lies
    // above, and the edge opens evenly to both sides of it, whatever that share is.
    air /= 0.303 * sqrt(1.0 + fine * fine);
    float share = clamp(pass.coverage, 0.01, 0.99);
    float middle = log((1.0 - share) / share) / 1.7;
    float half_ = mix(0.06, 2.4, pass.softness * sqrt(pass.softness));
    return smoothstep(middle - half_, middle + half_, air);
}

/// The turbulence: the bend in x and y and the blur's reach, all in points.
fragment float4 skinGPUHeatFieldFragment(SkinHeatOut in [[stage_in]],
                                         constant SkinGPUHeatPass &pass [[buffer(0)]]) {
    float2 point = pass.origin + in.uv * pass.extent;
    // Hot air lies in layers, so its swells are wider than they are tall.
    float2 p = float2(point.x, point.y * 1.3) / pass.size + float2(0, pass.rise);
    p += 0.3 * skinHeatNoise(float3(p * 0.5625, 0.5 * pass.boil), 17, int2(36, 128));
    float2 bend = skinHeatNoise(float3(p, pass.boil), 0, int2(64, 256));
    if (pass.detail > 0.0) {
        bend += 0.5 * pass.detail * skinHeatNoise(float3(p * 2.125 + 5.3, 1.5 * pass.boil), 43, int2(136, 384));
    }
    // The heat comes in slow waves.
    float gust = 0.85 + 0.5 * skinHeatNoise1(float3(p * 0.28125, 0.5 * pass.boil), 71, int2(18, 128));
    float patch_ = pass.coverage > 0.0 ? skinHeatPatches(point, pass) : 0.0;
    bend *= pass.distortion * clamp(gust, 0.35, 1.3) * (1.0 + 0.6 * patch_);
    return float4(bend, pass.blur * patch_, 1.0);
}

/// The pyramid's first level: four bilinear reads whose low pass is zero where the level would
/// begin to alias.
fragment float4 skinGPUHeatHalveFragment(SkinHeatOut in [[stage_in]],
                                         texture2d<float> source [[texture(0)]],
                                         sampler linear [[sampler(0)]]) {
    float2 t = 1.0 / float2(source.get_width(), source.get_height());
    return 0.25 * (source.sample(linear, in.uv + t * float2(-1, -1)) + source.sample(linear, in.uv + t * float2(1, -1))
                   + source.sample(linear, in.uv + t * float2(-1, 1)) + source.sample(linear, in.uv + t * float2(1, 1)));
}

/// Each further level: the bloom's 13-tap filter, with alpha.
fragment float4 skinGPUHeatDownFragment(SkinHeatOut in [[stage_in]],
                                        texture2d<float> source [[texture(0)]],
                                        sampler linear [[sampler(0)]]) {
    float2 uv = in.uv, t = 1.0 / float2(source.get_width(), source.get_height());
    float4 inner = source.sample(linear, uv + t * float2(-1, -1)) + source.sample(linear, uv + t * float2(1, -1))
                 + source.sample(linear, uv + t * float2(-1, 1)) + source.sample(linear, uv + t * float2(1, 1));
    float4 edges = source.sample(linear, uv + t * float2(0, -2)) + source.sample(linear, uv + t * float2(-2, 0))
                 + source.sample(linear, uv + t * float2(2, 0)) + source.sample(linear, uv + t * float2(0, 2));
    float4 corners = source.sample(linear, uv + t * float2(-2, -2)) + source.sample(linear, uv + t * float2(2, -2))
                   + source.sample(linear, uv + t * float2(-2, 2)) + source.sample(linear, uv + t * float2(2, 2));
    return inner * 0.125 + edges * 0.0625 + corners * 0.03125 + source.sample(linear, uv) * 0.125;
}

/// One whole level of the pyramid through a cubic B-spline, in four bilinear reads.
static float4 skinHeatSpline(texture2d<float> pyramid, float2 uv, uint lod) {
    constexpr sampler whole(filter::linear, mip_filter::nearest, address::clamp_to_edge);
    float2 size = float2(pyramid.get_width(lod), pyramid.get_height(lod));
    float2 position = uv * size - 0.5;
    float2 base = floor(position);
    float2 f = position - base;
    float2 f2 = f * f, f3 = f2 * f;
    float2 w0 = (1.0 - 3.0 * f + 3.0 * f2 - f3) / 6.0;
    float2 w1 = (4.0 - 6.0 * f2 + 3.0 * f3) / 6.0;
    float2 w3 = f3 / 6.0;
    float2 g0 = w0 + w1, g1 = 1.0 - g0;
    float2 h0 = (base - 0.5 + w1 / g0) / size;
    float2 h1 = (base + 1.5 + w3 / g1) / size;
    float mip = float(lod);
    return g0.y * (g0.x * pyramid.sample(whole, float2(h0.x, h0.y), level(mip))
                   + g1.x * pyramid.sample(whole, float2(h1.x, h0.y), level(mip)))
         + g1.y * (g0.x * pyramid.sample(whole, float2(h0.x, h1.y), level(mip))
                   + g1.x * pyramid.sample(whole, float2(h1.x, h1.y), level(mip)));
}

/// A tent of nine reads `step` pixels apart, for radii of a few pixels.
static float4 skinHeatTent(texture2d<float> scene, sampler linear, float2 uv, float2 step) {
    float4 edges = scene.sample(linear, uv + float2(step.x, 0)) + scene.sample(linear, uv - float2(step.x, 0))
                 + scene.sample(linear, uv + float2(0, step.y)) + scene.sample(linear, uv - float2(0, step.y));
    float4 corners = scene.sample(linear, uv + step) + scene.sample(linear, uv - step)
                   + scene.sample(linear, uv + float2(step.x, -step.y)) + scene.sample(linear, uv + float2(-step.x, step.y));
    return (4.0 * scene.sample(linear, uv) + 2.0 * edges + corners) / 16.0;
}

/// The surface through the turbulence. A reach spreads about 0.43 of itself; a pyramid level
/// through the spline spreads just under one of its texels.
fragment float4 skinGPUHeatFragment(SkinHeatOut in [[stage_in]],
                                    constant SkinGPUHeatPass &pass [[buffer(0)]],
                                    texture2d<float> scene [[texture(0)]],
                                    texture2d<float> field [[texture(1)]],
                                    texture2d<float> pyramid [[texture(2)]],
                                    sampler linear [[sampler(0)]]) {
    float3 air = field.sample(linear, in.uv).xyz * pass.pointScale;
    float2 uv = (in.position.xy + air.xy) / pass.surface;
    float reach = air.z;
    if (reach < 0.25) { return scene.sample(linear, uv); }
    float4 near = float4(0);
    if (reach < 4.2) {
        near = skinHeatTent(scene, linear, uv, min(0.608 * reach, 1.5) / pass.surface);
        if (reach <= 2.5) { return near; }
    }
    float depth = clamp(log2(0.449 * reach), 1.0, max(1.0, pass.levels));
    uint lower = uint(depth);
    float next = depth - float(lower);
    float4 soft = skinHeatSpline(pyramid, uv, lower - 1);
    if (next > 0.01) { soft = mix(soft, skinHeatSpline(pyramid, uv, lower), next); }
    return reach < 4.2 ? mix(near, soft, smoothstep(2.5, 4.2, reach)) : soft;
}
