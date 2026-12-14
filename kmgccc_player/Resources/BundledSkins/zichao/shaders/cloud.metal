// 字潮 · 星云
//
// 一层有厚度的星云。每个像素沿视线穿过云层走若干步，逐步累积（比尔-朗伯衰减），每步
// 再朝光源补采一次密度作自遮挡：迎光的一侧亮，厚处像暗尘带一样沉下去。
//
// 形：大团先经三维卷曲扰动（domain warp），密度用宽而软的过渡取出，整体偏薄、成片；
// 高频 octave 掺一点侵蚀，在片里拉出丝缕，而不是把边缘蚀成一朵朵实心的云。
//
// 噪声用梯度噪声（gradient noise，五次插值）。值噪声在每个格点上的梯度为零，等值面
// 会在格点处收成尖角、在格面两侧出现折痕；去掉逐帧抖动以后，那些折痕就是画面上一块块
// 硬边。梯度噪声的等值面在格面上是连续的，不会留下折痕。
//
// 纵深：视线从「近层距离」走到它的（1 + 纵深）倍。深度 t 处，镜头的位移只剩 1/t，画面
// 上的一点对应 t 倍大的世界：远处的云更小、跟得更少。步子按指数分布，近密远疏。越远
// 越暗，最后沉进底雾。
//
// 光：朝光源走三步取光程，厚处暗、薄处亮；再叠一层多次散射的近似，厚云不会成为一团
// 死黑的剪影。银边只出现在迎光的薄边上。
//
// 底雾：视线走完后剩下的透光落在一层很暗的低频雾上，底下不露纯黑；最暗处接近底色。
//
// 颜色：受光色是主色，其余颜色是三维空间里的一片缓慢变化的染色场，随卷曲一起扭动，
// 用宽的过渡与连续的混合晕开，没有硬边。
//
// 步子取固定中点，没有跨帧状态：同一组输入永远得到同一张画面，尺寸变化、全屏切换和
// 恢复都不会留下旧帧。画在 backdrop 的 GPU 图层里，LUT、颗粒、热扰动与失焦都作用于它。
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
//  12  细节强度（按 App 外观给：日间画面亮，雾纹的明暗起伏显得多，取小；夜间画面暗，
//      同样的起伏沉进暗部与颗粒，取大）
//  13  分区大小（stageMin 倍）、分区明暗、暗处色偏（越暗越浓、色相按色系偏移的强度）、
//      深色外观暗区（浅色外观为 0）
//  14  封面上色多少（0 关）、封面大小（stageMin 倍）、封面细节（整张封面横向保留的像素数）、
//      封面塑形（封面亮处云更厚的程度）
//  15  封面随卷曲流动

// 噪声在整数格点上周期重复（256 格），哈希只做整数位运算。镜头走多远，采样
// 坐标都不会在远处出现格点边界。
constant float zcPeriod = 256.0;

static inline uint zcHashU(int3 cell) {
    uint3 v = uint3(cell) & uint3(255u);
    uint h = v.x * 0x8da6b343u ^ v.y * 0xd8163841u ^ v.z * 0xcb1ab31fu;
    h ^= h >> 15; h *= 0x2c1b3c6du; h ^= h >> 12; h *= 0x297a2d39u; h ^= h >> 15;
    return h;
}

// 16 个方向的梯度（其中四个重复，Perlin 的经典取法）。
static inline float zcGrad(int3 cell, float3 f) {
    uint h = zcHashU(cell) & 15u;
    float u = h < 8u ? f.x : f.y;
    float v = h < 4u ? f.y : ((h == 12u || h == 14u) ? f.x : f.z);
    return ((h & 1u) == 0u ? u : -u) + ((h & 2u) == 0u ? v : -v);
}

// 五次淡入淡出：二阶导数在格点上也连续，等值面不会在格面留折痕。
static inline float zcNoise(float3 x) {
    x -= zcPeriod * floor(x / zcPeriod);
    float3 i = floor(x);
    float3 f = x - i;
    int3 c = int3(i);
    float3 w = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    float n000 = zcGrad(c, f);
    float n100 = zcGrad(c + int3(1, 0, 0), f - float3(1, 0, 0));
    float n010 = zcGrad(c + int3(0, 1, 0), f - float3(0, 1, 0));
    float n110 = zcGrad(c + int3(1, 1, 0), f - float3(1, 1, 0));
    float n001 = zcGrad(c + int3(0, 0, 1), f - float3(0, 0, 1));
    float n101 = zcGrad(c + int3(1, 0, 1), f - float3(1, 0, 1));
    float n011 = zcGrad(c + int3(0, 1, 1), f - float3(0, 1, 1));
    float n111 = zcGrad(c + int3(1, 1, 1), f - float3(1, 1, 1));
    return mix(mix(mix(n000, n100, w.x), mix(n010, n110, w.x), w.y),
               mix(mix(n001, n101, w.x), mix(n011, n111, w.x), w.y), w.z) * 1.45;
}

// 每个 octave 转一下方向，免得噪声沿坐标轴排成格子。
constant float3x3 zcRot = float3x3(float3( 0.00,  0.80,  0.60),
                                   float3(-0.80,  0.36, -0.48),
                                   float3(-0.60, -0.48,  0.64));

// 卷曲：两个低频噪声推开采样点，大团因此舒展流动。
static inline float3 zcWarp(float3 p, float amount, float flow) {
    float3 q = p * 0.35 + float3(0.0, 0.0, flow * 0.12);
    float2 push = float2(zcNoise(q), zcNoise(q + float3(5.2, 1.3, 2.8))) * 0.42;
    return p + float3(push * amount, 0.0);
}

// 大片的形状：以低频为主，三个 octave，整体成团、圆润舒展，不碎成杂乱小块。
static inline float zcBase(float3 p) {
    float n = 0.72 * zcNoise(p);
    p = zcRot * p * 2.02;
    n += 0.21 * zcNoise(p);
    p = zcRot * p * 2.05;
    n += 0.07 * zcNoise(p);
    return saturate(0.5 + 1.02 * n);
}

// 内部的雾纹：两个高频 octave。
static inline float zcStrands(float3 p) {
    float n = 0.62 * zcNoise(p);
    p = zcRot * p * 2.07;
    n += 0.38 * zcNoise(p);
    return saturate(0.5 + 0.70 * n);
}

// 雾纹再被一层噪声推开一次（与原先烟雾同样的二次卷曲），浓淡打旋、晕开。
static inline float zcSwirl(float3 q, float flow) {
    float3 r = q * 0.7 + float3(0.0, 0.0, flow * 0.2);
    float2 push = float2(zcNoise(r + float3(1.7, 9.2, 3.3)), zcNoise(r + float3(8.3, 2.8, 6.1))) * 0.5;
    return zcStrands(q + float3(push * 1.0, 0.0));
}

// 朝光源的遮挡只看大片的前两个 octave。
static inline float zcShade(float3 p) {
    float n = 0.64 * zcNoise(p) + 0.36 * zcNoise(zcRot * p * 2.03);
    return saturate(0.5 + 0.62 * n);
}

// 光路上的云：用同一套形状与更宽的过渡，避免自遮挡切出硬边折痕。
static inline float zcDensityLight(float3 p, float threshold, float soft) {
    return smoothstep(threshold - soft * 0.85, threshold + soft * 1.35, zcShade(p));
}

// 分区：世界空间里极低频的明暗场，0 是暗区，1 是亮区。镜头走到哪里，就进到哪一片。
static inline float zcRegion(float2 xy, float units, float night) {
    float2 r = xy / max(units, 1e-3);
    float n = 0.65 * zcNoise(float3(r, 3.7)) + 0.35 * zcNoise(float3(r * 2.1, 8.2));
    // 亮区占大半：一个镜头里多是亮的，暗区只是少数几片，镜头之间才有明显的明暗之别。
    // 深色外观（night）把门槛抬高，暗区更大、更常遇到。
    return smoothstep(0.15 + 0.22 * night, 0.65 + 0.15 * night, saturate(0.5 + 0.62 * n));
}

static inline float3 zcLinear(float4 c) { return pow(max(c.rgb, float3(0.0)), float3(2.2)); }
static inline float zcLuma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

// 线性 sRGB 与 OKLab 互换（与 App 的 OKColor 同一套系数）。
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

// 暗部的色相偏移，取自 App 取色引擎的 `familyShadowDrift`（色相 0 到 1）：红偏宝石红，黄橙
// 偏琥珀，黄绿避开荧光，绿偏橄榄，青偏蓝，蓝偏靛，紫偏酒红。引擎按色系分段取值；这里在
// 各色系的中心之间线性过渡，染色场里色相缓缓变化时不会在分段处跳变出一道边。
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

// 越暗越浓、色相按色系偏一点。`dark` 0 到 1，`amount` 为整体强度（1 为设计值：彩度至多
// 多四成，色相偏移为引擎暗部值的 2.5 倍，蓝约偏 9°）。近黑处本身彩度极低，浓也有限。
static inline float3 zcDeepen(float3 c, float dark, float amount) {
    if (dark <= 0.0 || amount <= 0.0) { return c; }
    float3 lab = zcToOKLab(c);
    float chroma = length(lab.yz);
    if (chroma < 1e-4) { return c; }
    float h = atan2(lab.z, lab.y) / (2.0 * M_PI_F);
    h = h - floor(h);
    float k = dark * amount;
    float hue = (h + zcShadowDrift(h) * 2.5 * k) * 2.0 * M_PI_F;
    float c2 = chroma * (1.0 + 0.4 * k);
    return max(zcFromOKLab(float3(lab.x, c2 * cos(hue), c2 * sin(hue))), float3(0.0));
}

// 染色场：在三维里缓慢变化的大片色域；多少由宽过渡决定，颜色之间连续混合。取未卷曲的
// 位置：卷曲会把色域拉成一道道竖条。
static inline float3 zcTint(float3 lead, float3 zone0, float3 zone1, float3 zone2, float3 w, float scale, float share) {
    float3 q = float3(w.xy * scale, w.z * 0.25);
    float amount = 0.7 * zcNoise(q + float3(3.1, 7.7, 1.9)) + 0.3 * zcNoise(q * 0.5 + float3(8.4, 1.2, 6.6));
    float centre = 0.66 - 0.32 * saturate(share);
    amount = smoothstep(centre - 0.25, centre + 0.3, saturate(0.5 + 0.62 * amount));
    if (amount <= 0.0) { return lead; }
    float which = saturate(0.5 + 0.62 * zcNoise(q * 0.7 + float3(11.3, 2.9, 5.1))) * 2.0;
    float3 pick = mix(zone0, zone1, saturate(which));
    pick = mix(pick, zone2, saturate(which - 1.0));
    pick *= zcLuma(lead) / max(zcLuma(pick), 1e-3);
    return mix(lead, min(pick, float3(1.5)), 0.6 * amount);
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
    int steps = clamp(int(shape.z), 3, 40);
    float angle = shape.w * M_PI_F / 180.0;
    float3 toLight = normalize(float3(cos(angle), -sin(angle), -0.55));

    // 相位不截断：噪声虽周期，但坐标在查表前还要被缩放、旋转，
    // 截断会在缩放后的格点上留下一次整片云的跳变。缓慢的流速在 float 精度内可以连续走数年。
    float flow = u.time * motion.x * 0.05;
    // 云量决定从场的哪个高度切出云体。切得低（靠近噪声的平均值以下）才有成块的体积；
    // 切在中位数上，等值面会连成一条条细丝，看上去就是破碎的硬边。
    float threshold = mix(0.68, 0.32, saturate(motion.y));
    float sigma = max(motion.z, 0.0);
    float shade = max(motion.w, 0.0);
    float detailGain = clamp(skinArg(in, 12).x, 0.2, 2.5);
    float strands = saturate(zoneArgs.z * detailGain);
    // 明暗起伏另乘一次：夜间暗部里要更大的起伏才看得出同样多的细节。
    float relief = 0.3 * detailGain;
    float2 cam = camera.xy * max(zoneArgs.w, 0.05);
    // 镜头先除以云团尺度；s·t 很小，float 在整段播放里都够用。
    float2 camUnits = cam / feature;
    float2 camPhase = camUnits;
    float silver = max(extra.x, 0.0);
    float sink = saturate(extra.y);
    float warp = max(extra.z, 0.0);
    float detailScale = max(extra.w, 0.5);
    float tNear = max(more.x, 0.5);
    float tFar = tNear * (1.0 + depth);
    float floorAmount = max(more.y, 0.0);
    float dustAmount = max(more.z, 0.0);
    float brightness = max(more.w, 0.0);
    float4 regionArgs = skinArg(in, 13);
    float regionUnits = stageMin * max(regionArgs.x, 0.2) / feature;
    float contrast = saturate(regionArgs.y);
    // 深色外观的暗区强度（0 为浅色外观）：暗区更大、更暗、云更少。
    float night = clamp(regionArgs.w, 0.0, 2.0);
    float tintScale = feature / max(zoneArgs.y, 1.0);
    float3 drift = float3(flow * 0.35, -flow * 0.08, flow * 0.12);

    // 变化极慢的量（分区明暗、染色、边缘软硬、封面色）在中间深度取一次，不必每步都算。
    float tMid = tNear * sqrt(1.0 + depth);
    float3 midPlain = float3(camPhase + s * tMid / feature, tMid * 0.28) + drift;
    float3 midPoint = zcWarp(midPlain, warp, flow);

    // 封面上色：封面铺成中间深度上的一张大画（镜像平铺，走到哪里都有画面），每个像素
    // 取它所在位置的颜色。取的是封面的模糊版本（mip），`coverDetail` 为整张封面横向
    // 保留的像素数，越大越认得出。颜色顺着云的卷曲稍稍流动；亮度按封面平均亮度换算到
    // 受光色的亮度，封面自身的明暗关系保留下来。封面亮处云更厚、暗处更稀，构图于是也
    // 进到云的形状里。
    float4 coverArgs = skinArg(in, 14);
    float coverMix = saturate(coverArgs.x) * (in.artwork.get_width() > 1 ? 1.0 : 0.0);
    float3 coverLit = lead, coverShadow = shadow;
    float coverRelief = 0.0;
    if (coverMix > 0.0) {
        float coverUnits = stageMin * max(coverArgs.y, 0.3);
        float2 plane = cam / tMid + s;
        float2 swirl = (midPoint.xy - midPlain.xy) * feature / tMid * max(skinArg(in, 15).x, 0.0);
        float2 cuv = (plane + swirl) / coverUnits + 0.5;
        cuv = cuv - 2.0 * floor(cuv * 0.5);
        cuv = 1.0 - abs(1.0 - cuv);
        float coverLevel = log2(max(float(in.artwork.get_width()) / max(coverArgs.z, 4.0), 1.0));
        float3 coverColor = zcLinear(skinArtwork(in, cuv, coverLevel));
        float coverAverage = max(zcLuma(zcLinear(skinArtwork(in, float2(0.5), 16.0))), 1e-3);
        float coverRatio = zcLuma(coverColor) / coverAverage;
        // 暗的封面提亮至多三倍：倍数太大，深色天空会被推成一片刺眼的饱和色。
        float coverGain = min(zcLuma(lead) / coverAverage, 3.0);
        coverLit = min(coverColor * coverGain, float3(1.6));
        coverShadow = coverColor * min(zcLuma(shadow) / coverAverage, 3.0);
        coverRelief = clamp(coverRatio - 1.0, -1.0, 1.0) * max(coverArgs.w, 0.0) * coverMix;
    }

    // 底雾：同一片云在最远处的延续（同样的卷曲与大片形状，只取前两个 octave、门槛放低），
    // 远处的云沉下去时接着的是自己的形状，不是另一层图。最暗处是底色。
    float3 farPoint = zcWarp(float3(camPhase + s * tFar / feature, tFar * 0.28) + drift, warp, flow);
    float fog = smoothstep(threshold - 0.3, threshold + 0.25, zcShade(farPoint));
    float3 farPlain = float3(camPhase + s * tFar / feature, tFar * 0.28) + drift;
    float3 floorTint = mix(zcTint(lead, zone0, zone1, zone2, farPlain, tintScale, zoneArgs.x), coverLit, coverMix);
    shadow = mix(shadow, coverShadow, 0.7 * coverMix);
    // 云的空隙里透出底雾，大多仍有一层暗暗的色；只有空隙与底雾的空处重合的一小片接近
    // 纯黑，而不死黑。
    float farRegion = zcRegion(farPoint.xy, regionUnits, night);
    // 底雾是一层带着云色的微光，空处也留三成五：云的空隙透出的是暗下去的同色雾，不是
    // 黑洞，镜头走进去时从亮雾缓缓沉到暗雾。底色与背光色本身近黑（线性亮度不到 1%），
    // 只靠它们，空隙处便是一个个黑洞。微光只取受光色的两成：再亮，远近一样亮，纵深就平了。
    float3 backdrop = base * mix(1.0 - 0.3 * contrast, 1.0, farRegion)
                    + floorAmount * mix(0.35, 1.0, fog) * mix(1.0 - (0.5 + 0.35 * night) * contrast, 1.0, farRegion)
                      * (shadow * 0.45 + floorTint * 0.2 * brightness);

    float region = zcRegion(midPoint.xy, regionUnits, night);
    // 暗区只是稍暗、云稍少，不会整片沉下去；接近纯黑的只有空隙与暗尘。深色外观里暗区
    // 沉得更深、云更稀。
    float glow = mix(1.0 - (0.4 + 0.25 * night) * contrast, 1.0 + 0.2 * contrast, region) * brightness;
    float localThreshold = threshold + (1.0 - region) * contrast * (0.04 + 0.06 * night) - 0.12 * coverRelief;
    float3 lit = mix(zcTint(lead, zone0, zone1, zone2, midPlain, tintScale * 0.5, zoneArgs.x), coverLit, coverMix);
    // 边缘虚实：一片低频场决定这一带的云边是柔和收敛还是大面积晕开。
    float edge = mix(0.24, 0.72, smoothstep(0.25, 0.75, saturate(0.5 + 0.62 * zcNoise(midPoint * 0.32 + float3(41.0, 7.0, 13.0)))));
    // 过渡宽度：宽而柔的过渡让星云像发光的星际尘雾，而不是硬边实心云块。
    float soft = mix(0.28, 0.58, edge);

    // 步子落在每格中点，不做逐像素抖动。梯度噪声的等值面是连续的，中点采样的误差是一整片
    // 平滑的低频偏差，不是噪点，也不随帧闪。
    float logSpan = log(tFar / tNear);
    float3 lightDirFar = toLight;

    float transmittance = 1.0;
    float3 color = float3(0.0);
    float tPrev = tNear;
    for (int i = 0; i < steps; i++) {
        // 指数分布的步子：t = 近层 × e^(u·ln(远/近))。
        float t = tNear * exp((float(i) + 0.5) / float(steps) * logSpan);
        float dt = t - tPrev; tPrev = t;
        float f = (t - tNear) / (tFar - tNear);
        // 近处缓缓淡入，远端淡出。
        float envelope = smoothstep(0.0, 0.15, f) * (1.0 - smoothstep(0.7, 1.0, f));
        // 近处略收、远处更散，形成前后虚实层次。噪声 z 轴按 0.28 压缩，避免 12 步采样在纵深上欠采样出切片硬边。
        float stepEdge = soft * mix(0.80, 1.38, f);
        float3 p = float3(camPhase + s * t / feature, t * 0.28) + drift;
        float3 w = zcWarp(p, warp * 0.42, flow);

        float baseD = smoothstep(localThreshold - stepEdge * 0.85, localThreshold + stepEdge * 1.15, zcBase(w));
        if (baseD <= 0.001) { continue; }
        // 核与边分离：星云中心保持舒展少细节，外缘变薄并让丝缕蚀出细碎半透明的羽化感。
        float core = smoothstep(0.22, 0.78, baseD);
        float rimBand = (1.0 - core) * smoothstep(0.0, 0.28, baseD);
        float3 q = float3(w.xy * detailScale, w.z * detailScale * 0.35);
        float fine = smoothstep(0.18, 0.84, zcSwirl(q + float3(0.0, flow * 0.4, flow * 0.1), flow));
        float edgeErode = mix(1.0, 0.20 + 1.25 * fine, strands * (1.0 - 0.75 * core));
        float d = saturate(baseD * edgeErode);
        // 边缘薄如轻纱、核心温润饱满，整体保持半透明层次而非不透明实体。
        d = mix(d * d * 0.72, d * (0.55 + 0.45 * d), core);
        // 暗尘：只吸光、不发光，顺着外缘与丝缕轻轻压出层次；必须随 baseD 平滑淡入，
        // 否则在 baseD == 0.001 的截断处会突然吸光，在云团外围切出一圈硬黑边。
        float grit = saturate(0.5 + 0.62 * zcNoise(q * 0.55 + float3(17.3, 4.1, 9.7)));
        float dustFade = smoothstep(0.0, 0.28, baseD);
        float dust = smoothstep(0.66, 0.94, 0.45 * grit + 0.55 * (1.0 - fine)) * dustAmount * envelope * dustFade * (1.0 - 0.55 * core);
        d *= envelope;
        if (d < 0.002 && dust < 0.002) { continue; }

        // 星云散射与柔光自遮挡：用更宽的采样步与温和的衰减，让中心保留星云内在微光，
        // 避免厚处被压出硬边黑折痕。
        float3 lp = w + lightDirFar * 0.35;
        float od = zcDensityLight(lp, localThreshold, stepEdge * 1.35) * 0.45;
        lp = w + lightDirFar * 1.0;
        od += zcDensityLight(lp, localThreshold, stepEdge * 1.45) * 0.75;
        lp = w + lightDirFar * 2.0;
        od += zcDensityLight(lp, localThreshold, stepEdge * 1.60) * 1.10;
        float tau = shade * od * sigma * 0.24;
        float light = exp(-tau);
        // 多次散射与星云内发光：中心温润透亮，薄边顺着光向散开。
        float multi = 0.52 * exp(-tau * 0.40) + 0.24 * exp(-tau * 0.15);
        float facing = saturate(dot(normalize(float3(cos(angle), -sin(angle), 0.35)), toLight) * 0.5 + 0.5);
        float lit01 = saturate(0.10 + 0.68 * light + 0.34 * multi + 0.16 * core);
        float translucent = exp(-2.4 * d * sigma);
        lit01 = saturate(lit01 + 0.28 * translucent * facing);
        float3 c = mix(shadow * 0.62, lit, lit01);
        // 中心减少明暗碎纹，细节主要落在外缘丝缕上，实现虚实结合。
        c *= 1.0 + relief * (fine - 0.5) * strands * (0.28 + 0.72 * rimBand);
        // 银边：只落在迎光的薄边丝缕上，柔和提亮而不生硬。
        float rim = pow(1.0 - baseD, 2.2) * light * facing * (0.45 + 0.55 * fine);
        c += lit * silver * rim * 0.75;
        // 近处的云亮一些，远处的早早沉进底雾：远近的明暗差就是纵深。
        c *= glow * mix(1.22, 1.0, f);
        // 越远越暗：原地压暗，再靠向底雾，形状不断。中段起就开始沉。
        float far = sink * smoothstep(0.0, 0.78, f);
        c = mix(c, c * 0.3 + backdrop * 0.7, far);

        float alpha = 1.0 - exp(-d * sigma * 0.58 * dt);
        color += transmittance * alpha * c;
        // 暗尘柔和吸光，保留后方星云的半透明纵深。
        float dustAlpha = 1.0 - exp(-dust * sigma * 1.35 * dt);
        color += transmittance * (1.0 - alpha) * dustAlpha * shadow * 0.32 * glow;
        transmittance *= (1.0 - alpha) * (1.0 - 0.62 * dustAlpha);
        if (transmittance < 0.02) { break; }
    }
    color += transmittance * backdrop;
    // 越暗越浓、色相越偏：以受光的云为亮端，按这一像素在它与近黑之间的位置决定。
    float brightL = max(zcToOKLab(lit * glow).x, 0.1);
    float dark = 1.0 - smoothstep(0.04, brightL, zcToOKLab(color).x);
    color = zcDeepen(color, dark, max(regionArgs.z, 0.0));

    // 每一帧都由（镜头相位、演化相位、像素）直接算出，不读上一帧：尺寸变化、
    // 全屏切换和恢复都不会留下旧画面的残影，也没有需要平均的逐帧噪声。
    float3 encoded = pow(max(color, float3(0.0)), float3(1.0 / 2.2));
    if (!all(isfinite(encoded))) { encoded = pow(max(base, float3(0.0)), float3(1.0 / 2.2)); }
    return float4(encoded, 1.0);
}
