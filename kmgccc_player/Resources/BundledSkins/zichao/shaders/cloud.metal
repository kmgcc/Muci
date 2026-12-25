// 字潮 · 星云
//
// 一整片连续的深空三维星云：沿标准三维透视射线穿过连续深空（近层远退在歌词后方，近远
// 约 2.05x 连续立体视差，无相机位移拉扯、无放射拉丝、无分层薄片、无环状重影），36 步指数
// 采样 + 蓝噪声子步长抖动做比尔-朗伯体积积分。
// - 明暗分工（发光星云 + 暗尘遮蔽云）：三维空间内所有云团共享同一片连续丝滑的四阶各向同性
//   三维梯度气雾场（1x / 2.04x / 4.2x / 8.8x）；另一独立三维受光场决定哪几片云团被星光从
//   内部或背后点亮、哪几片保持暗调作为半透明暗尘遮蔽物。当前方暗云掠过发光星云前时，自然
//   遮出深邃立体阴影与丝滑柔亮的背光亮脊，移动时前后错落纵深分明；其余大片夜空沉静退暗。
// - 无损画质性能优化：
//   1. 使用宿主预烘焙的 128³ rg16Float 周期五次三维梯度噪声 3D 纹理（单次硬件三线性采样同时取
//      两阶 octave），替代循环内海量 ALU 格点哈希，画质等价且 GPU 提速约 4x–5x；
//   2. 步进循环内全面采用 FP16（half）算术降低寄存器压力、提升 Apple GPU SIMD 占用率；
//   3. 低频 0.65x 流体偏移在循环外做近/中/远三点预采与二次插值，暗尘云跳过光照补采。
//
// args（每项 float4，颜色为 sRGB）：
//   0  镜头 x、镜头 y（点）、缩放、stageMin（点）
//   1  流速、云量、浓度、自遮挡
//   2  云团大小（stageMin 倍）、纵深、步数、光向（度，0 向右、90 向上）
//   3  底色            4  背光色            5  受光色（主色）
//   6–8  染色
//   9  染色多少、染色尺度（点）、丝缕、视差
//  10  银边、远处隐没、卷曲、细节
//  11  近层距离、底雾、暗尘、亮度
//  12  细节强度（按 App 外观给：日间取小、夜间取大）
//  13  分区大小（stageMin 倍）、分区明暗、暗处色偏、深色外观暗区（浅色外观为 0）
//  14  封面上色多少（0 关）、封面大小（stageMin 倍）、封面细节、封面塑形
//  15  封面随卷曲流动

// 每个 octave 旋转坐标系，避免沿坐标轴排成格子。
constant float3x3 zcRot = float3x3(float3( 0.00,  0.80,  0.60),
                                   float3(-0.80,  0.36, -0.48),
                                   float3(-0.60, -0.48,  0.64));

// Interleaved Gradient Noise (Jimenez 2014)：子步长蓝噪声抖动，消除切片且无可见颗粒。
static inline float zcIGN(float2 pixelPos) {
    return fract(52.9829189 * fract(dot(pixelPos, float2(0.06711056, 0.00583715))));
}

static inline float2 zcSampleWarp(SkinInputs in, float3 p, float flow) {
    float3 q = p * 0.65;
    return float2(skinNoise3D(in, q + float3(2.7, 8.1, flow * 0.10)),
                  skinNoise3D(in, q + float3(9.3, 1.9, 4.7 + flow * 0.10)));
}

// 世界空间低频分区明暗场。
static inline float zcRegion(SkinInputs in, float2 xy, float units, float night) {
    float2 r = xy / max(units, 1e-3);
    float n = 0.65 * skinNoise3D(in, float3(r, 3.7)) + 0.35 * skinNoise3D(in, float3(r * 2.1, 8.2));
    return smoothstep(0.18 + 0.24 * night, 0.68 + 0.14 * night, saturate(0.5 + 0.62 * n));
}

static inline float3 zcLinear(float4 c) { return pow(max(c.rgb, float3(0.0)), float3(2.2)); }
static inline float zcLuma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

// 线性 sRGB 与 OKLab 互换（Metal 无 cbrt，立方根用 pow）。
static inline float3 zcToOKLab(float3 c) {
    float l = 0.4122214708 * c.r + 0.5363325363 * c.g + 0.0514459929 * c.b;
    float m = 0.2119034982 * c.r + 0.6806995451 * c.g + 0.1073969566 * c.b;
    float s = 0.0883024619 * c.r + 0.2817188376 * c.g + 0.6299787005 * c.b;
    float3 q = pow(max(float3(l, m, s), float3(0.0)), float3(1.0 / 3.0));
    return float3(0.2104542553 * q.x + 0.7936177850 * q.y - 0.0040720468 * q.z,
                  1.9779984951 * q.x - 2.4285922050 * q.y + 0.4505937099 * q.z,
                  0.0259040371 * q.x + 0.7827717662 * q.y - 0.8086757660 * q.z);
}

static inline float3 zcFromOKLab(float3 lab) {
    float l = lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z;
    float m = lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z;
    float s = lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z;
    l = l * l * l; m = m * m * m; s = s * s * s;
    return float3(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                 -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                 -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s);
}

constant float zcDriftHue[9]   = {0.00, 0.13, 0.27, 0.41, 0.55, 0.69, 0.84, 0.93, 1.00};
constant float zcDriftShift[9] = {0.006, -0.012, -0.008, -0.005, 0.008, 0.010, -0.008, 0.005, 0.006};

static inline float zcShadowDrift(float h) {
    for (int i = 1; i < 9; i++) {
        if (h <= zcDriftHue[i]) {
            float t = (h - zcDriftHue[i - 1]) / (zcDriftHue[i] - zcDriftHue[i - 1]);
            return mix(zcDriftShift[i - 1], zcDriftShift[i], t);
        }
    }
    return zcDriftShift[8];
}

static inline float3 zcDeepen(float3 c, float dark, float amount) {
    if (dark <= 0.0 || amount <= 0.0) { return c; }
    float3 lab = zcToOKLab(c);
    float chroma = length(lab.yz);
    if (chroma < 1e-4) { return c; }
    float h = atan2(lab.z, lab.y) / (2.0 * M_PI_F);
    h = h - floor(h);
    float k = dark * amount;
    float hue = (h + zcShadowDrift(h) * 2.5 * k) * 2.0 * M_PI_F;
    float c2 = chroma * (1.0 + 0.40 * k);
    return max(zcFromOKLab(float3(lab.x, c2 * cos(hue), c2 * sin(hue))), float3(0.0));
}

// 染色场：未卷曲的三维低频色域，颜色柔和晕开。
static inline float3 zcTint(SkinInputs in, float3 lead, float3 zone0, float3 zone1, float3 zone2, float3 w, float scale, float share) {
    float3 q = float3(w.xy * scale, w.z * 0.28);
    float amount = 0.7 * skinNoise3D(in, q + float3(3.1, 7.7, 1.9)) + 0.3 * skinNoise3D(in, q * 0.5 + float3(8.4, 1.2, 6.6));
    float centre = 0.64 - 0.32 * saturate(share);
    amount = smoothstep(centre - 0.25, centre + 0.28, saturate(0.5 + 0.62 * amount));
    if (amount <= 0.0) { return lead; }
    float which = saturate(0.5 + 0.62 * skinNoise3D(in, q * 0.7 + float3(11.3, 2.9, 5.1))) * 2.0;
    float3 pick = mix(zone0, zone1, saturate(which));
    pick = mix(pick, zone2, saturate(which - 1.0));
    pick *= zcLuma(lead) / max(zcLuma(pick), 1e-3);
    return mix(lead, min(pick, float3(1.5)), 0.70 * amount);
}

float4 zichaoCloud(float2 uv, constant SkinUniforms& u, SkinInputs in) {
    float4 camera = skinArg(in, 0), motion = skinArg(in, 1), shape = skinArg(in, 2);
    float4 zoneArgs = skinArg(in, 9), extra = skinArg(in, 10), more = skinArg(in, 11);
    float3 base = zcLinear(skinArg(in, 3));
    float3 shadow = zcLinear(skinArg(in, 4));
    float3 lead = zcLinear(skinArg(in, 5));
    float3 zone0 = zcLinear(skinArg(in, 6)), zone1 = zcLinear(skinArg(in, 7)), zone2 = zcLinear(skinArg(in, 8));

    float stageMin = max(camera.w, 1.0);
    float zoom = max(camera.z, 0.05);
    float2 sizePoints = u.resolution / max(u.pixelsPerPoint, 1e-3);
    float2 s = (uv - 0.5) * sizePoints / zoom;

    float feature = stageMin * max(shape.x, 0.05);
    float depth = max(shape.y, 0.1);
    int steps = clamp(int(round(shape.z)), 24, 56);
    float angle = shape.w * M_PI_F / 180.0;
    float3 toLight = normalize(float3(cos(angle), -sin(angle), -0.45));

    float flow = u.time * motion.x * 0.05;
    float threshold = mix(0.66, 0.44, saturate(motion.y));
    float sigma = max(motion.z, 0.0);
    float shade = max(motion.w, 0.0);
    float detailGain = clamp(skinArg(in, 12).x, 0.2, 2.5);
    float strands = saturate(zoneArgs.z * detailGain);
    half foldGain = half(clamp(0.75 + 0.42 * strands, 0.65, 1.20));
    float2 cam = camera.xy * max(zoneArgs.w, 0.05);
    float2 camPhase = cam / feature;
    float silver = max(extra.x, 0.0);
    float sink = saturate(extra.y);
    float warpAmp = clamp(max(extra.z, 0.0) / 1.2, 0.0, 1.5) * 0.32;
    float detailRatio = clamp(max(extra.w, 0.5) / 2.2, 0.75, 1.45);
    float oct3Scale = 2.06 * pow(detailRatio, 0.25);
    float oct4Scale = 2.10 * pow(detailRatio, 0.25);
    float oct3Freq = 2.04 * oct3Scale;
    float oct4Freq = oct3Freq * oct4Scale;

    float tNearParam = max(more.x, 0.5);
    float floorAmount = max(more.y, 0.0);
    float dustAmount = max(more.z, 0.0);
    float brightness = max(more.w, 0.0);
    float4 regionArgs = skinArg(in, 13);
    float regionUnits = stageMin * max(regionArgs.x, 0.2) / feature;
    float contrast = saturate(regionArgs.y);
    float night = clamp(regionArgs.w, 0.0, 2.0);
    float nightFactor = saturate(night);
    float tintScale = feature / max(zoneArgs.y, 1.0);
    float3 drift = float3(flow * 0.20, -flow * 0.05, flow * 0.08);

    // 标准三维透视射线（与镜头位移完全解耦，无横向拉扯；近层远退，近远 2.05x 连续立体视差）。
    float tNear = tNearParam * 1.25;
    float tFar  = tNear * (1.0 + depth * 0.478);
    float tMid  = sqrt(tNear * tFar);
    float logSpan = log(tFar / tNear);
    float worldScale = 0.44;
    float zNear = tNear * 0.45;
    float zSpan = 2.25 * (0.60 + 0.18 * depth);
    float zFar  = zNear + zSpan;
    float zMid  = 0.5 * (zNear + zFar);

    float2 sFeat = s / feature;
    float sFeatLen = length(sFeat);

    float3 nearPlain = float3((camPhase + sFeat * tNear) * worldScale, zNear) + drift;
    float3 midPlain  = float3((camPhase + sFeat * tMid)  * worldScale, zMid)  + drift;
    float3 farPlain  = float3((camPhase + sFeat * tFar)  * worldScale, zFar)  + drift;

    // 低频 0.65x 三维流体偏移在循环外做近/中/远三点预采，循环内二次插值。
    half2 wNear = half2(zcSampleWarp(in, nearPlain, flow));
    half2 wMid  = half2(zcSampleWarp(in, midPlain,  flow));
    half2 wFar  = half2(zcSampleWarp(in, farPlain,  flow));

    // 封面上色（bgStyle == 'cover' 时生效）。
    float4 coverArgs = skinArg(in, 14);
    float coverMix = saturate(coverArgs.x) * (in.artwork.get_width() > 1 ? 1.0 : 0.0);
    float3 coverLit = lead, coverShadow = shadow;
    float coverRelief = 0.0;
    if (coverMix > 0.0) {
        float coverUnits = stageMin * max(coverArgs.y, 0.3);
        float2 plane = cam / tMid + s;
        float2 cNudge = float2(
            skinNoise3D(in, midPlain * 0.55 + float3(2.3, 5.7, 0.0)),
            skinNoise3D(in, midPlain * 0.55 + float3(8.1, 1.9, 4.3))
        );
        float2 swirl = cNudge * feature * 0.14 * max(skinArg(in, 15).x, 0.0);
        float2 cuv = (plane + swirl) / coverUnits + 0.5;
        cuv = cuv - 2.0 * floor(cuv * 0.5);
        cuv = 1.0 - abs(1.0 - cuv);
        float coverLevel = log2(max(float(in.artwork.get_width()) / max(coverArgs.z, 4.0), 1.0));
        float3 coverColor = zcLinear(skinArtwork(in, cuv, coverLevel));
        float coverAverage = max(zcLuma(zcLinear(skinArtwork(in, float2(0.5), 16.0))), 1e-3);
        float coverRatio = zcLuma(coverColor) / coverAverage;
        float coverGain = min(zcLuma(lead) / coverAverage, 3.0);
        coverLit = min(coverColor * coverGain, float3(1.6));
        coverShadow = coverColor * min(zcLuma(shadow) / coverAverage, 3.0);
        coverRelief = clamp(coverRatio - 1.0, -1.0, 1.0) * max(coverArgs.w, 0.0) * coverMix;
    }

    float3 nearLit = mix(zcTint(in, lead, zone0, zone1, zone2, nearPlain, tintScale * 0.45, zoneArgs.x), coverLit, coverMix);
    float3 farLit  = mix(zcTint(in, lead, zone0, zone1, zone2, farPlain,  tintScale * 0.60, zoneArgs.x), coverLit, coverMix);
    shadow = mix(shadow, coverShadow, 0.7 * coverMix);

    // 沉静深邃的夜空底雾（深色模式幽暗留白，浅色模式清透柔和）。
    float farN = saturate(0.5 + 0.72 * skinNoise3D(in, farPlain));
    float fog = smoothstep(threshold - 0.18, threshold + 0.34, farN);
    float farRegion = zcRegion(in, farPlain.xy, regionUnits * worldScale, night);
    float darkAtten = mix(1.0, 0.30, nightFactor);
    float3 backdrop = base * mix(1.0 - 0.36 * contrast, 0.84, farRegion) * mix(1.0, 0.48, nightFactor)
                    + floorAmount * darkAtten * mix(0.08, 0.44, fog)
                      * mix(1.0 - (0.45 + 0.25 * night) * contrast, 0.80, farRegion)
                      * (shadow * 0.40 + farLit * 0.06 * brightness);

    float region = zcRegion(in, midPlain.xy, regionUnits * worldScale, night);
    float modeLift = mix(0.96, 1.48, nightFactor);
    half glow = half(mix(1.0 - (0.24 + 0.16 * night) * contrast, 1.0 + 0.22 * contrast, region) * brightness * modeLift);
    half localThreshold = half(threshold + (1.0 - region) * contrast * (0.02 + 0.025 * night) - 0.10 * coverRelief);

    half3 darkOccluder = half3(mix(mix(base * 0.86, shadow * 0.88, 0.55), mix(base * 0.36, shadow * 0.34, 0.65), nightFactor));
    half3 shadowMist = half3(mix(shadow * mix(0.92, 0.62, nightFactor), nearLit * 0.26, 0.32));

    half3 nearBodyTone = mix(shadowMist, half3(nearLit), 0.60h);
    half3 farBodyTone  = mix(shadowMist, half3(farLit),  0.60h);
    half3 nearGlowTone = half3(nearLit * 1.32 + float3(0.10 * zcLuma(nearLit)));
    half3 farGlowTone  = half3(farLit  * 1.32 + float3(0.10 * zcLuma(farLit)));
    half3 backdropH = half3(backdrop);

    float sharpRaw = saturate(0.5 + 0.88 * skinNoise3D(in, float3(midPlain.xy * 0.85, midPlain.z * 0.55) + float3(41.0, 7.0, 13.0)));
    half spatialSharp = half(smoothstep(0.22, 0.72, sharpRaw));

    float jitter = zcIGN(in.position);
    float du = 1.0 / float(steps);
    float dz = zSpan * du;
    float raySlopeXY = sFeatLen * worldScale;
    float logStep = logSpan * du;
    float tStepMul = exp(logStep);
    float t = tNear * exp(jitter * logStep);
    float uStep = jitter * du;

    half illumLo = half(mix(0.14, 0.34, nightFactor));
    half illumHi = half(mix(0.62, 0.78, nightFactor));
    half occDarkGain = half(mix(0.95, 0.50, nightFactor));
    half occDarkMul = half(1.08 + 0.24 * saturate(dustAmount));
    half rimScale = half(0.26 + silver * 0.46);
    float3 lightOffset = toLight * 0.28;
    half sigmaExt = half(sigma * 1.28 * dz);
    half shadeSigma = half(shade * sigma * 0.30);
    half nightFactorH = half(nightFactor);
    half sinkH = half(sink);
    float2 camScaled = camPhase * worldScale + drift.xy;
    float2 sScaled = sFeat * worldScale;
    float zBase = zNear + drift.z;
    float3x3 rotHigh = (zcRot * oct3Scale) * (zcRot * 2.04);

    half transmittance = 1.0h;
    half3 color = half3(0.0h);

    for (int i = 0; i < steps; i++, uStep += du, t *= tStepMul) {
        half uH = half(uStep);
        half envelope = smoothstep(0.0h, 0.10h, uH) * (1.0h - smoothstep(0.80h, 1.0h, uH));
        if (envelope <= 0.001h) { continue; }

        half b0 = (1.0h - uH) * (1.0h - 2.0h * uH);
        half b1 = 4.0h * uH * (1.0h - uH);
        half b2 = uH * (2.0h * uH - 1.0h);
        half2 wVec = b0 * wNear + b1 * wMid + b2 * wFar;

        float3 p = float3(camScaled + sScaled * t, zBase + zSpan * uStep);
        float3 wp = p + float3(float2(wVec) * warpAmp, 0.0);

        half depthFocus = 1.0h - smoothstep(0.28h, 0.88h, uH);
        half sharpness = saturate(spatialSharp * (0.28h + 0.72h * depthFocus));
        half edgeSoft = mix(0.24h, 0.085h, sharpness);

        half2 n12 = skinNoise3DPairH(in, wp);
        half n1 = n12.x, n2 = n12.y;
        half macro = 0.5h + 0.78h * (0.68h * n1 + 0.32h * n2);
        if (macro < localThreshold - edgeSoft - 0.18h) { continue; }

        float dt = t * logStep;
        float stepLen = length(float2(raySlopeXY * dt, dz));
        half lod3 = half(smoothstep(0.95, 0.22, stepLen * oct3Freq));
        half lod4 = half(smoothstep(0.92, 0.18, stepLen * oct4Freq)) * (1.0h - smoothstep(0.55h, 0.94h, uH));

        half n3 = 0.0h, n4 = 0.0h;
        if (lod3 > 0.02h) {
            float3 p3 = rotHigh * wp + float3(float(wVec.y) * 0.20, -float(wVec.x) * 0.20, 0.0);
            half2 n34 = skinNoise3DPairH(in, p3);
            n3 = n34.x * lod3;
            n4 = n34.y * lod4;
        }

        half full = 0.5h + 0.86h * (0.42h * n1 + 0.24h * n2 + 0.21h * n3 + 0.13h * n4);
        if (full < localThreshold - edgeSoft) { continue; }

        half rawD = smoothstep(localThreshold - edgeSoft, localThreshold + edgeSoft * 1.40h, full);
        if (rawD <= 0.002h) { continue; }

        // 逐命中步三维受光场：完整保留暗尘遮蔽云与发光星云亮核的锐利立体对比。
        half illumNoise = skinNoise3DH(in, float3(p.xy * 0.92, p.z * 0.72) + float3(13.7, -9.4, 5.3));
        half illumRaw = saturate(0.5h + 0.92h * illumNoise);
        half starBase = smoothstep(illumLo, illumHi, illumRaw);
        half starLit = mix(starBase, starBase * sqrt(starBase), nightFactorH * 0.55h);
        half depthBias = mix(0.76h, 1.24h, smoothstep(0.08h, 0.72h, uH));
        half localIllum = saturate(starLit * depthBias);

        // 暗尘遮蔽云无需朝光源补采，直接跳过光照噪声。
        half directLight = 0.45h, multiScatter = 0.65h, crestLit = 0.5h;
        if (localIllum > 0.03h) {
            half l1 = 0.5h + 0.78h * skinNoise3DH(in, p + lightOffset);
            half od = smoothstep(localThreshold - 0.16h, localThreshold + 0.26h, l1) * 1.15h;
            half tau = shadeSigma * od;
            directLight = exp(-tau);
            multiScatter = exp(-tau * 0.28h);
            crestLit = smoothstep(-0.66h, 0.72h, clamp((full - l1) * (1.0h / 0.28h), -1.2h, 1.2h));
        }

        // 丝滑背光褶皱（乘法替代 pow，保留锐利亮脊）。
        half foldBase = saturate(1.0h - abs(0.38h * n2 + 0.40h * n3 + 0.22h * n4));
        half fold = foldBase * foldBase * sqrt(foldBase);
        half thinCrest = exp(-1.5h * rawD) * (1.0h - exp(-4.8h * rawD)) * 2.3h;
        half silkyFold = fold * (0.38h + 0.62h * sharpness) * foldGain;

        half edgeFade = smoothstep(0.03h, 0.62h, rawD);
        half d = mix(rawD * sqrt(rawD), rawD, sharpness * 0.72h) * envelope;

        half uColor = smoothstep(0.05h, 0.88h, uH);
        half3 bodyTone = mix(nearBodyTone, farBodyTone, uColor);
        half3 glowTone = mix(nearGlowTone, farGlowTone, uColor);

        half scatter = (0.30h + 0.44h * directLight * mix(0.56h, 1.18h, crestLit) + 0.28h * multiScatter)
                     * (0.76h + 0.62h * thinCrest * silkyFold);
        half litStrength = saturate(localIllum * scatter * mix(0.56h, 1.0h, edgeFade));

        half3 c;
        if (litStrength < 0.26h) {
            c = mix(darkOccluder, shadowMist, litStrength * (1.0h / 0.26h));
        } else if (litStrength < 0.64h) {
            c = mix(shadowMist, bodyTone, (litStrength - 0.26h) * (1.0h / 0.38h));
        } else {
            c = mix(bodyTone, glowTone, (litStrength - 0.64h) * (1.0h / 0.36h));
        }

        half rimWhisper = localIllum * thinCrest * silkyFold * (0.45h + 0.55h * directLight)
                        * mix(0.55h, 1.12h, crestLit) * rimScale;
        half depthLuma = glow * mix(1.18h, 0.62h, smoothstep(0.0h, 0.90h, uH));
        half occluderGain = mix(occDarkGain, 1.0h, smoothstep(0.0h, 0.35h, localIllum));
        c = (c * occluderGain + glowTone * rimWhisper) * depthLuma;

        half farHaze = sinkH * smoothstep(0.24h, 0.94h, uH);
        c = mix(c, c * 0.24h + backdropH * 0.76h, farHaze);

        half occMul = mix(occDarkMul, 0.92h, localIllum);
        half alpha = 1.0h - exp(-d * sigmaExt * occMul);
        color += transmittance * alpha * c;
        transmittance *= (1.0h - alpha);
        if (transmittance < 0.02h) { break; }
    }

    float3 outColor = float3(color) + float(transmittance) * backdrop;

    // 越暗越浓、色相按色系轻偏。
    float brightL = max(zcToOKLab(nearLit * float(glow)).x, 0.1);
    float dark = 1.0 - smoothstep(0.04, brightL, zcToOKLab(outColor).x);
    outColor = zcDeepen(outColor, dark, max(regionArgs.z, 0.0) * 0.85);

    // 柔和的高光滚降。
    float knee = mix(0.28, 0.18, nightFactor);
    outColor = outColor / (1.0 + knee * outColor);

    float3 encoded = pow(max(outColor, float3(0.0)), float3(1.0 / 2.2));
    if (!all(isfinite(encoded))) { encoded = pow(max(base, float3(0.0)), float3(1.0 / 2.2)); }
    return float4(encoded, 1.0);
}
