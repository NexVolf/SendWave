#include <metal_stdlib>
using namespace metal;

#ifdef EDGEPORTAL_SWIFTUI_METALLIB
#include <SwiftUI/SwiftUI_Metal.h>
#endif

struct PortalUniforms {
    float2 viewSize;
    float2 center;
    float2 radii;               // (rx, ry) in points
    int edge;                   // 0 = left, 1 = right, 2 = top
    int mode;                   // 0 = proximity_bloom, 1 = liquid_merge, 2 = aurora_island
    float ringScale;
    float glowIntensity;
    float anticipationAmount;
    float successFlash;
    float gradientAngle;
    float specularAngle;
    float strokeWidth;
    float innerStrokePxWidth;
    float innerStrokeOpacity;
    float grainAmplitude;
    float reduceMotion;
    float reduceTransparency;
    float scaleFactor;
    float progress;
    float timeSec;
    float islandMorph;
};

struct VertexOut {
    float4 position [[position]];
    float2 pointPos;
};

// Pearlescent Liquid Glass Apple-style iridescent palette (icy white core -> sky cyan -> violet -> blush pearl)
constant float3 kLiquidPalette[5] = {
    float3(0.86, 0.94, 1.00), // Icy Sky White
    float3(0.64, 0.88, 1.00), // Cool Glacier Cyan
    float3(0.76, 0.65, 0.99), // Soft Amethyst Lavender
    float3(0.98, 0.78, 0.94), // Pearlescent Rose
    float3(1.00, 0.87, 0.76)  // Warm Champagne Mist
};

static inline float3 sampleLiquidPalette(float phase) {
    float u = fract(phase) * 5.0;
    int i0 = int(floor(u)) % 5;
    int i1 = (i0 + 1) % 5;
    float f = smoothstep(0.0, 1.0, fract(u));
    return mix(kLiquidPalette[i0], kLiquidPalette[i1], f);
}

static inline float interleavedGradientNoise(float2 pixelCoord) {
    return fract(52.9829189 * fract(dot(pixelCoord, float2(0.06711056, 0.00583715))));
}

static inline float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

// Soft starry bokeh dust + 4-point specular micro-sparkles inside the liquid glass mist
static inline float sampleBokehLayer(float2 uv, float cellScale, float t, float driftOffset) {
    float2 p = uv / cellScale + float2(driftOffset, 0.0);
    float2 id = floor(p);
    float2 gv = fract(p) - 0.5;
    float rnd = hash21(id);
    if (rnd < 0.72) {
        return 0.0;
    }
    float2 jitter = float2(hash21(id + 13.7), hash21(id + 29.3)) - 0.5;
    float2 d = gv - jitter * 0.58;
    float dist = length(d);
    float twinkle = 0.45 + 0.55 * sin(t * (1.8 + rnd * 2.6) + rnd * 6.28318);
    float radius = mix(0.055, 0.14, fract(rnd * 17.3));
    float mote = exp(-pow(dist / radius, 2.0)) * twinkle;
    // Crisp subtle 4-point star glint on brightest particles
    float crossGlint = 0.0;
    if (rnd > 0.90) {
        float gx = exp(-abs(d.x) * 34.0) * exp(-abs(d.y) * 9.0);
        float gy = exp(-abs(d.y) * 34.0) * exp(-abs(d.x) * 9.0);
        crossGlint = (gx + gy) * 0.65 * twinkle;
    }
    return mote + crossGlint;
}

vertex VertexOut portalVertex(uint vid [[vertex_id]], constant PortalUniforms &u [[buffer(0)]]) {
    const float2 corners[6] = {
        float2(0.0, 0.0),
        float2(1.0, 0.0),
        float2(0.0, 1.0),
        float2(1.0, 0.0),
        float2(1.0, 1.0),
        float2(0.0, 1.0)
    };
    float2 uv = corners[vid];
    VertexOut out;
    out.pointPos = uv * u.viewSize;
    float2 ndc = float2(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
    out.position = float4(ndc, 0.0, 1.0);
    return out;
}

static inline float smin(float a, float b, float k) {
    float kk = max(0.0001, k);
    float h = clamp(0.5 + 0.5 * (b - a) / kk, 0.0, 1.0);
    return mix(b, a, h) - kk * h * (1.0 - h);
}

static inline float liquidDropletSDF(float2 p, float2 anchor, float2 dropletCenter, float rA, float rD, float kSmooth) {
    float dA = length(p - anchor) - rA;
    float dD = length(p - dropletCenter) - rD;
    return smin(dA, dD, kSmooth);
}

static inline float3 sampleAuroraPalette(float phase) {
    // Mode 3 border gradient (#FF6778, #FFBA71, #BC82F3, #8D99FF)
    const float3 kAurora[4] = {
        float3(1.000, 0.404, 0.471), // #FF6778
        float3(1.000, 0.729, 0.443), // #FFBA71
        float3(0.737, 0.510, 0.953), // #BC82F3
        float3(0.553, 0.600, 1.000)  // #8D99FF
    };
    float u = fract(phase) * 4.0;
    int i0 = int(floor(u)) % 4;
    int i1 = (i0 + 1) % 4;
    float f = smoothstep(0.0, 1.0, fract(u));
    return mix(kAurora[i0], kAurora[i1], f);
}

fragment half4 portalFragment(VertexOut in [[stage_in]], constant PortalUniforms &u [[buffer(0)]]) {
    float2 p = in.pointPos;

    float edgeMask = 1.0;
    float edgeDist = 0.0;
    float edgeAlong = 0.0;
    float alongCenter = 0.0;
    float2 localWaveCoord = float2(0.0);

    if (u.edge == 0) {
        edgeMask = step(0.0, p.x);
        edgeDist = p.x;
        edgeAlong = p.y;
        alongCenter = u.center.y;
        localWaveCoord = float2(edgeDist, (edgeAlong - alongCenter) * 0.56);
    } else if (u.edge == 1) {
        edgeMask = step(p.x, u.viewSize.x);
        edgeDist = u.viewSize.x - p.x;
        edgeAlong = p.y;
        alongCenter = u.center.y;
        localWaveCoord = float2(edgeDist, (edgeAlong - alongCenter) * 0.56);
    } else {
        edgeMask = step(0.0, p.y);
        edgeDist = p.y;
        edgeAlong = p.x;
        alongCenter = u.center.x;
        localWaveCoord = float2(edgeDist, (edgeAlong - alongCenter) * 0.56);
    }
    if (edgeMask < 0.5) {
        return half4(0.0);
    }

    float t = u.reduceMotion > 0.5 ? 0.0 : u.timeSec;
    float3 accumRGB = float3(0.0);
    float accumAlpha = 0.0;

    // 1. Anticipation pulse: silky thin pearlescent water-glass hairline along bezel
    if (u.anticipationAmount > 0.004) {
        float halfSpan = mix(65.0, 165.0, clamp(u.anticipationAmount, 0.0, 1.0));
        float spanMask = exp(-pow(abs(edgeAlong - alongCenter) / halfSpan, 2.0) * 1.3);
        float core = exp(-edgeDist / 3.2) * spanMask;
        float veil = exp(-edgeDist / 26.0) * spanMask * 0.52;
        float3 tint = mix(float3(1.0), sampleLiquidPalette(u.gradientAngle * 0.16 + (edgeAlong - alongCenter) * 0.002), 0.45);
        float power = u.anticipationAmount * (core * 0.95 + veil);
        accumRGB += tint * power;
        accumAlpha = max(accumAlpha, clamp(power * 0.88, 0.0, 1.0));
    }

    // 2. Mode-specific GPU shader rendering
    if (u.ringScale > 0.01 || u.glowIntensity > 0.01) {
        float open = clamp(u.ringScale, 0.0, 1.25);
        float pullBoost = 0.45 + 0.55 * clamp(u.progress, 0.0, 1.0);
        float2 uv = p / max(float2(1.0), u.viewSize);
        float minDim = max(1.0, min(u.viewSize.x, u.viewSize.y));
        float rotPhase = u.gradientAngle * 0.1591549;

        if (u.mode == 1) {
            // --- MODE 2: Liquid Glass Merge + Apple White-Core Bloom + Rainbow Gradient + Water Waves ---
            float depthScale = mix(72.0, 235.0, clamp(open * 0.92, 0.0, 1.15)) * (0.84 + 0.16 * pullBoost);
            float spanScale = mix(135.0, 390.0, clamp(open * 0.92, 0.0, 1.15));
            float nx = edgeDist / max(1.0, depthScale);
            float ny = (edgeAlong - alongCenter) / max(1.0, spanScale);

            float screenDepth = (u.edge == 2) ? max(1.0, u.viewSize.y) : max(1.0, u.viewSize.x);
            float edgeNormDist = clamp(edgeDist / screenDepth, 0.0, 1.0);
            float2 relScreen = (p - u.center) / max(1.0, length(u.viewSize) * 0.62);
            float rFull = length(relScreen);

            // Apple rainbow + luminous white light portal bloom expanding smoothly from the edge
            float rainbowPhase = rotPhase * 0.62
                + uv.x * 0.42
                + uv.y * 0.36
                - edgeNormDist * 0.28
                + (u.reduceMotion > 0.5 ? 0.0 : 0.06 * sin(rFull * 7.5 - t * 2.2));
            float3 spectralRGB = 0.5 + 0.5 * cos(6.2831853 * (rainbowPhase + float3(0.00, 0.33, 0.67)));
            float3 lightPastelRainbow = mix(spectralRGB, float3(0.97, 0.98, 1.00), 0.30);

            float waveReach = mix(0.32, 1.48, smoothstep(0.0, 0.85, open));
            float pageWash = exp(-pow(rFull / max(0.08, waveReach), 1.45)) * smoothstep(0.02, 0.24, open);
            if (u.reduceTransparency > 0.5) {
                pageWash *= 0.60;
            }
            float washAlpha = pageWash * (0.28 + 0.16 * pullBoost) * u.glowIntensity;
            float3 washColor = lightPastelRainbow * (washAlpha * 0.96);

            // 4 flowing undulating water-wave layers (white light + lilac + rose + glacier cyan)
            const float3 kWaveColors[4] = {
                float3(1.000, 1.000, 1.000),
                float3(0.737, 0.510, 0.953),
                float3(1.000, 0.404, 0.471),
                float3(0.553, 0.600, 1.000)
            };
            const float kWaveDepth[4] = { 0.34, 0.56, 0.78, 1.00 };
            const float kWaveSpeed[4] = { 2.2, -1.8, 1.5, -1.2 };
            const float kWaveOpacity[4] = { 0.88, 0.68, 0.56, 0.54 };

            float3 layeredWaveRGB = float3(0.0);
            float layeredWaveAlpha = 0.0;
            for (int wi = 0; wi < 4; ++wi) {
                float ph = u.reduceMotion > 0.5 ? 0.0 : (t * kWaveSpeed[wi] + float(wi) * 1.15);
                float sineEdge = u.reduceMotion > 0.5 ? 0.0 : (sin(ny * 4.4 + ph) * 0.15 + cos(ny * 7.2 - ph * 0.7) * 0.07);
                float lNx = (edgeDist / max(1.0, depthScale * kWaveDepth[wi])) + sineEdge * 0.28;
                float env = exp(-pow(max(0.0, lNx), 1.45) * 1.80) * exp(-ny * ny * 1.05);
                float wAlpha = env * kWaveOpacity[wi] * u.glowIntensity;
                layeredWaveRGB += kWaveColors[wi] * wAlpha;
                layeredWaveAlpha = max(layeredWaveAlpha, wAlpha);
            }

            // Concentric water-wave caustics + bright white portal core light at contact edge
            float rPt = length(localWaveCoord);
            float theta = atan2(localWaveCoord.y, max(localWaveCoord.x, 1.0));
            float w1 = sin(rPt * 0.135 - t * 5.4);
            float w2 = sin(rPt * 0.078 - t * 3.2 + theta * 1.15) * 0.55;
            float waveMask = u.reduceMotion > 0.5 ? 0.0 : ((w1 + w2) / 1.55) * exp(-rPt / (135.0 + 95.0 * open)) * smoothstep(2.0, 20.0, rPt);
            float causticPeak = pow(clamp(waveMask, 0.0, 1.0), 2.0) * (0.52 + 0.44 * pullBoost);
            float whiteEdgeBloom = exp(-edgeDist / 16.0) * exp(-ny * ny * 1.15) * (0.72 + 0.35 * open);
            float edgeMeniscus = exp(-edgeDist / 2.4) * exp(-ny * ny * 1.50) * u.innerStrokeOpacity * 2.4 * (0.58 + 0.35 * open);

            // Drifting starry bokeh particles drawn into the portal
            float envMask = clamp(layeredWaveAlpha * 1.25, 0.0, 1.0);
            float sparkles = 0.0;
            if (u.reduceMotion < 0.5 && u.reduceTransparency < 0.5 && envMask > 0.04) {
                float driftDir = (u.edge == 1) ? -1.0 : 1.0;
                float b1 = sampleBokehLayer(p, 26.0, t, t * 0.28 * driftDir);
                float b2 = sampleBokehLayer(p + float2(73.0, 119.0), 17.0, t * 1.15, t * 0.36 * driftDir);
                sparkles = (b1 * 0.78 + b2 * 0.58) * envMask * u.glowIntensity;
            }

            float3 bloomMistColor = layeredWaveRGB
                + mix(lightPastelRainbow, float3(1.0), 0.56) * (causticPeak * 0.74 + sparkles * 0.96)
                + float3(1.0) * (edgeMeniscus + whiteEdgeBloom * 0.78);
            float bloomMistAlpha = max(layeredWaveAlpha, max(causticPeak * 0.58, max(whiteEdgeBloom * 0.65, max(edgeMeniscus, sparkles * 0.74))));

            // Liquid Glass SDF smooth-min droplet & chromatic dispersion neck
            float2 dir = (u.edge == 0) ? float2(1.0, 0.0) : ((u.edge == 1) ? float2(-1.0, 0.0) : float2(0.0, 1.0));
            float drag = clamp(u.progress, 0.0, 1.05);
            float snapT = smoothstep(0.88, 0.96, drag);
            float stretchDist = mix(0.02, 0.34, drag) * minDim * open;
            float2 dropletCenter = u.center + dir * stretchDist;

            float rAnchor = (0.088 - 0.042 * snapT) * minDim * clamp(open, 0.15, 1.15);
            float rDrop = (0.068 + 0.032 * drag) * minDim * clamp(open, 0.15, 1.15);
            float kSmooth = mix(0.24, 0.012, smoothstep(0.20, 0.94, drag)) * minDim * (1.0 - snapT);

            float d = liquidDropletSDF(p, u.center, dropletCenter, rAnchor, rDrop, kSmooth);
            float eps = 2.0;
            float gx = liquidDropletSDF(p + float2(eps, 0.0), u.center, dropletCenter, rAnchor, rDrop, kSmooth)
                     - liquidDropletSDF(p - float2(eps, 0.0), u.center, dropletCenter, rAnchor, rDrop, kSmooth);
            float gy = liquidDropletSDF(p + float2(0.0, eps), u.center, dropletCenter, rAnchor, rDrop, kSmooth)
                     - liquidDropletSDF(p - float2(0.0, eps), u.center, dropletCenter, rAnchor, rDrop, kSmooth);
            float2 nrm = normalize(float2(gx, gy) + float2(1e-4));

            float insideMask = smoothstep(1.5, -1.5, d);
            float outerHalo = exp(-max(0.0, d) / (32.0 * open + 1.0)) * 0.52;
            float fresnelRim = exp(-abs(d) / max(1.0, 1.8 / max(u.scaleFactor, 1.0))) * (0.48 + 0.52 * insideMask);
            float specHighlight = pow(max(0.0, dot(nrm, normalize(float2(-0.55, -0.78)))), 5.0) * insideMask;

            float refrShift = (u.reduceTransparency > 0.5 ? 0.0 : 0.052) * (nrm.x + nrm.y);
            float basePh = rotPhase + nrm.y * 0.18;
            float3 glassRGB = float3(
                sampleLiquidPalette(basePh - refrShift).r,
                sampleLiquidPalette(basePh).g,
                sampleLiquidPalette(basePh + refrShift).b
            );
            float3 bodyCol = mix(glassRGB, float3(0.97, 0.99, 1.0), 0.54);

            float dropAlpha = (insideMask * 0.80 + outerHalo + fresnelRim * 0.78) * u.glowIntensity;
            float3 dropRGB = (bodyCol * insideMask * 0.80 + mix(glassRGB, lightPastelRainbow, 0.45) * outerHalo * 0.75 + float3(1.0) * (fresnelRim * 0.90 + specHighlight * 0.92)) * u.glowIntensity;

            accumRGB += washColor + bloomMistColor * u.glowIntensity + dropRGB;
            accumAlpha = max(accumAlpha, clamp(max(max(washAlpha, bloomMistAlpha * 0.90), dropAlpha), 0.0, 0.96));
        } else {
            // --- MODE 3: Aurora Edge + Island Morph Perimeter & Widen Corner Glow ---
            float2 cornerEdgeDist = min(p, u.viewSize - p);
            float borderDist = min(cornerEdgeDist.x, cornerEdgeDist.y);
            float cornerFactor = exp(-(max(cornerEdgeDist.x, cornerEdgeDist.y)) / 145.0);
            float coreWidth = mix(10.5, 20.0, cornerFactor) * (0.85 + 0.25 * pullBoost);
            float glowRadius = mix(40.0, 82.0, cornerFactor);

            float2 anchorNorm = u.center / max(float2(1.0), u.viewSize);
            float perimDist = length((uv - anchorNorm) * float2(u.viewSize.x / minDim, u.viewSize.y / minDim));
            float maxPerim = length(float2(u.viewSize.x / minDim, u.viewSize.y / minDim));
            float travelReach = clamp(open * 0.65 + u.progress * 0.45, 0.05, 1.08) * maxPerim;
            float travelMask = smoothstep(travelReach, max(0.0, travelReach - 0.18), perimDist);

            float borderCore = exp(-pow(borderDist / coreWidth, 2.0));
            float borderGlow = u.reduceTransparency > 0.5 ? 0.0 : exp(-borderDist / glowRadius) * mix(0.68, 0.90, cornerFactor);
            float phasePos = rotPhase + uv.x * 0.55 + uv.y * 0.45 - t * 0.08;
            float3 auroraCol = sampleAuroraPalette(phasePos);

            float power = (borderCore + borderGlow) * travelMask * clamp(open, 0.15, 1.15) * u.glowIntensity;
            accumRGB += auroraCol * power + float3(1.0) * (borderCore * 0.34 * power);
            accumAlpha = max(accumAlpha, clamp(power, 0.0, 0.96));
        }
    }

    // 3. Expanding water-drop splash ripple (+ micro-droplets in Mode 2) on commit / complete
    if (u.successFlash > 0.004) {
        float rSplash = length(localWaveCoord);
        float flashProgress = 1.0 - clamp(u.successFlash, 0.0, 1.0);
        float ringRadius = 18.0 + flashProgress * (u.mode == 1 ? 260.0 : 540.0);
        float splashBand = exp(-pow((rSplash - ringRadius) / 20.0, 2.0));
        float centerBloom = exp(-dot(localWaveCoord, localWaveCoord) / (115.0 * 115.0));

        float microDrops = 0.0;
        if (u.mode == 1 && u.reduceMotion < 0.5) {
            for (int di = 0; di < 8; ++di) {
                float ang = float(di) * (6.2831853 / 8.0) + u.gradientAngle * 0.25;
                float2 off = float2(cos(ang), sin(ang)) * (32.0 + flashProgress * 108.0);
                float dropR = mix(7.0, 1.5, flashProgress);
                microDrops += smoothstep(dropR + 2.0, dropR - 1.0, length((p - u.center) - off));
            }
        }

        float3 splashCol = mix(sampleLiquidPalette(u.gradientAngle * 0.16), float3(1.0), 0.72);
        float splashPower = u.successFlash * (splashBand * 0.82 + centerBloom * 0.58 + microDrops * 0.75);
        accumRGB += splashCol * splashPower;
        accumAlpha = max(accumAlpha, clamp(splashPower * 0.82, 0.0, 1.0));
    }

    // Smooth interleaved gradient dithering prevents banding in subtle white/pearl haze
    if (accumAlpha > 0.002 && u.grainAmplitude > 0.0) {
        float n1 = interleavedGradientNoise(in.position.xy);
        float n2 = interleavedGradientNoise(in.position.xy + float2(17.0, 31.0));
        float dither = ((n1 + n2) * 0.5 - 0.5) * u.grainAmplitude;
        accumRGB = max(float3(0.0), accumRGB + dither * accumAlpha);
    }

    accumAlpha = clamp(accumAlpha, 0.0, 1.0);
    return half4(half3(clamp(accumRGB, float3(0.0), float3(1.25))), half(accumAlpha));
}

#ifdef EDGEPORTAL_SWIFTUI_METALLIB
[[ stitchable ]] half4 portalColorEffect(float2 position, half4 color, float4 bounds, float timeSec, float grainAmp) {
    float n1 = interleavedGradientNoise(position);
    float n2 = interleavedGradientNoise(position + float2(13.0, 29.0));
    float grain = ((n1 + n2) * 0.5 - 0.5) * grainAmp;
    float sheen = 0.03 * sin(position.x * 0.035 + position.y * 0.025 + timeSec * 1.8);
    half3 rgb = clamp(color.rgb + half(grain + sheen) * color.a, half3(0.0), half3(1.0));
    return half4(rgb, color.a);
}
#endif
