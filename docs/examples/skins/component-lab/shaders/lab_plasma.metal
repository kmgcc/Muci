// Component Lab Metal shader — exercises shader@1, skinArtwork, skinSpectrum, skinArg, skinPrevious.
float4 skinFragment(float2 uv, constant SkinUniforms& u, SkinInputs in) {
    float t = u.time * 0.55;
    float2 centered = uv - 0.5;
    float dist = length(centered);

    // Subtle audio-reactive radial wave over blurred artwork.
    float spec = skinSpectrum(in, uv.x);
    float2 swirl = float2(
        sin(uv.y * 8.0 + t) * (0.018 + u.bass * 0.035),
        cos(uv.x * 7.0 - t * 0.8) * (0.018 + u.treble * 0.025)
    );
    float3 cover = skinArtwork(in, clamp(uv + swirl, 0.0, 1.0), 1.5).rgb;
    float3 accent = skinArg(in, 0).rgb;

    float ring = smoothstep(0.03, 0.0, abs(dist - (0.22 + u.level * 0.18)));
    float bar = smoothstep(0.0, 0.28, spec - (1.0 - uv.y) * 1.15);

    float3 col = cover * 0.55 + accent * (ring * 0.55 + bar * 0.42);
    float3 prev = skinPrevious(in, uv + float2(0.0, 0.002)).rgb;
    return float4(max(col, prev * 0.90), 1.0);
}
