#pragma once

#include <metal_stdlib>
using namespace metal;

// Overlapping wavelength bands. Each RGB column sums to one, preserving flat colours.
static inline float4 skinLensDispersion(float4 red, float4 yellow, float4 centre, float4 cyan, float4 blue) {
    const float3 longWave = float3(0.37, 0.02, 0.00);
    const float3 yellowGreen = float3(0.24, 0.27, 0.03);
    const float3 middle = float3(0.36, 0.42, 0.36);
    const float3 greenCyan = float3(0.03, 0.27, 0.24);
    const float3 shortWave = float3(0.00, 0.02, 0.37);
    float3 rgb = longWave * red.rgb + yellowGreen * yellow.rgb + middle * centre.rgb
               + greenCyan * cyan.rgb + shortWave * blue.rgb;
    float3 coverage = longWave * red.a + yellowGreen * yellow.a + middle * centre.a
                    + greenCyan * cyan.a + shortWave * blue.a;

    float shared = min(coverage.r, min(coverage.g, coverage.b));
    float peakCoverage = max(coverage.r, max(coverage.g, coverage.b));
    float separation = (peakCoverage - shared) / max(peakCoverage, 1e-4);

    // Soften neutral light that spills beyond the source or veils a separated fringe.
    // Subtract equally from the three channels to keep their colour differences intact.
    float neutral = min(rgb.r, min(rgb.g, rgb.b));
    float sourceNeutral = min(centre.r, min(centre.g, centre.b));
    float spill = 0.65 * max(neutral - sourceNeutral, neutral * separation);
    rgb = max(rgb - spill, float3(0));

    // Fade any matching spill in coverage too, while keeping coverage through the original shape.
    shared -= min(spill, max(0.0, shared - centre.a));
    // A fringe is as opaque as its strongest channel. Light brighter than its own coverage (lit
    // text) adds nothing here: raising alpha for it drew an ellipse where the dispersion begins.
    float3 covered = min(rgb, coverage);
    return float4(rgb, saturate(max(shared, max(covered.r, max(covered.g, covered.b)))));
}
