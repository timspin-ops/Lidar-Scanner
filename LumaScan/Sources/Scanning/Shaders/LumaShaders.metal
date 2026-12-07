#include <metal_stdlib>
using namespace metal;

// All structs shared with Swift strictly use float4 / float4x4 for identical 16-byte alignment.

struct CameraUniforms {
    float4 uvRow0;    // (a, c, tx, 0)
    float4 uvRow1;    // (b, d, ty, 0)
    float4 modeFlags; // x: overlayMode (0=unscannedMask, 1=mesh, 2=clean), y: cameraOff (0/1), z: nightPalette (0/1/2), w: elapsed
};

struct SceneUniforms {
    float4x4 viewProjection;
    float4 cameraPosAndTime;    // xyz = camera world pos, w = elapsed seconds
    float4 haloCenterAndRadius; // xyz = target/heal center, w = radius (<= 0 disables)
    float4 haloColorAndMode;    // rgb = color, w = mode (0 = object reticle, 1 = heal sphere)
};

struct CameraVertexOut {
    float4 position [[position]];
    float2 viewUV;
    float2 texCoord;
};

struct PointVertexIn {
    float4 positionAndConfidence; // xyz = world pos, w = confidence (0..1)
    float4 colorAndSize;          // rgb = color, w = point size
};

struct PointVertexOut {
    float4 position [[position]];
    float4 color;
    float pointSize [[point_size]];
    float confidence;
};

struct MeshOverlayVertexIn {
    float4 positionAndConfidence; // xyz = world pos, w = confidence (0..1)
    float4 normalAndClass;        // xyz = normal, w = semantic class / healed flag
};

struct MeshOverlayVertexOut {
    float4 position [[position]];
    float3 worldPos;
    float3 normal;
    float confidence;
    float semanticClass;
    float3 barycentric;
};

struct SimpleLineVertexIn {
    float4 positionAndAlpha; // xyz = world pos, w = alpha
    float4 color;            // rgb = color, w = unused
};

struct SimpleLineVertexOut {
    float4 position [[position]];
    float4 color;
};

// MARK: - Helpers

inline float3 paletteColor(float intensity, float paletteIndex) {
    if (paletteIndex < 0.5) {
        // Phosphor Night Vision (deep emerald -> bright lime-phosphor)
        float3 darkP = float3(0.01, 0.08, 0.03);
        float3 midP  = float3(0.08, 0.65, 0.25);
        float3 hiP   = float3(0.55, 1.00, 0.68);
        return intensity < 0.5
            ? mix(darkP, midP, intensity * 2.0)
            : mix(midP, hiP, (intensity - 0.5) * 2.0);
    } else if (paletteIndex < 1.5) {
        // Ice Sonar (deep navy -> electric cyan -> white)
        float3 darkS = float3(0.01, 0.04, 0.10);
        float3 midS  = float3(0.08, 0.52, 0.92);
        float3 hiS   = float3(0.82, 0.96, 1.00);
        return intensity < 0.5
            ? mix(darkS, midS, intensity * 2.0)
            : mix(midS, hiS, (intensity - 0.5) * 2.0);
    } else {
        // Thermal Amber/Magenta -> White-Hot
        float3 darkT = float3(0.06, 0.02, 0.14);
        float3 midT  = float3(0.88, 0.30, 0.12);
        float3 hiT   = float3(1.00, 0.92, 0.45);
        return intensity < 0.5
            ? mix(darkT, midT, intensity * 2.0)
            : mix(midT, hiT, (intensity - 0.5) * 2.0);
    }
}

// MARK: - Camera / Night-Vision / Unscanned-Overlay Composite Pass

vertex CameraVertexOut cameraBackgroundVertex(uint vid [[vertex_id]],
                                              constant CameraUniforms& u [[buffer(0)]]) {
    const float2 positions[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    const float2 viewUVs[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };

    float2 uv = viewUVs[vid];
    float2 mappedUV = float2(
        u.uvRow0.x * uv.x + u.uvRow0.y * uv.y + u.uvRow0.z,
        u.uvRow1.x * uv.x + u.uvRow1.y * uv.y + u.uvRow1.z
    );

    CameraVertexOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.viewUV = uv;
    out.texCoord = mappedUV;
    return out;
}

fragment float4 scannerCompositeFragment(CameraVertexOut in [[stage_in]],
                                         constant CameraUniforms& u [[buffer(0)]],
                                         texture2d<float, access::sample> texY [[texture(0)]],
                                         texture2d<float, access::sample> texCbCr [[texture(1)]],
                                         texture2d<float, access::sample> coverageTex [[texture(2)]],
                                         texture2d<float, access::sample> depthTex [[texture(3)]]) {
    constexpr sampler s(address::clamp_to_edge, filter::linear);
    constexpr sampler nearestS(address::clamp_to_edge, filter::nearest);

    float overlayMode = u.modeFlags.x;
    float cameraOff = u.modeFlags.y;
    float nightPalette = u.modeFlags.z;
    float elapsed = u.modeFlags.w;

    float d = depthTex.sample(nearestS, in.texCoord).r;

    // Camera-Off Dark Mode / Night Vision Path (zero RGB feed drawn)
    if (cameraOff > 0.5) {
        if (!isfinite(d) || d <= 0.10 || d > 5.5) {
            // Subtle tactical radar sweep on pitch-black OLED when out of LiDAR range
            float2 centered = in.viewUV - float2(0.5);
            float ring = smoothstep(0.004, 0.0, abs(length(centered) - fract(elapsed * 0.25) * 0.65));
            return float4(paletteColor(0.18, nightPalette) * ring * 0.45, 1.0);
        }

        // Compute screen-space Sobel depth gradient for crisp 3D structural edges & relief
        float2 texel = float2(1.0 / max(64.0, float(depthTex.get_width())),
                              1.0 / max(64.0, float(depthTex.get_height())));
        float dL = depthTex.sample(nearestS, in.texCoord - float2(texel.x, 0.0)).r;
        float dR = depthTex.sample(nearestS, in.texCoord + float2(texel.x, 0.0)).r;
        float dU = depthTex.sample(nearestS, in.texCoord - float2(0.0, texel.y)).r;
        float dD = depthTex.sample(nearestS, in.texCoord + float2(0.0, texel.y)).r;

        float gradX = (dR - dL) / max(0.25, d);
        float gradY = (dD - dU) / max(0.25, d);
        float3 pseudoNormal = normalize(float3(-gradX * 14.0, -gradY * 14.0, 1.0));
        float3 lightDir = normalize(float3(0.35, 0.55, 0.75));
        float diffuse = clamp(dot(pseudoNormal, lightDir) * 0.65 + 0.35, 0.12, 1.0);

        float edgeStrength = clamp((abs(dR - dL) + abs(dD - dU)) * 3.8, 0.0, 1.0);
        float distGlow = pow(clamp(1.0 - (d / 4.8), 0.08, 1.0), 1.35);

        // Contour rings every 0.5m make room depth effortless to read in total darkness
        float contour = smoothstep(0.05, 0.0, abs(fract(d * 2.0) - 0.5)) * 0.22;

        float intensity = clamp(distGlow * diffuse + edgeStrength * 0.55 + contour, 0.0, 1.0);
        float3 col = paletteColor(intensity, nightPalette);

        // In Dark 3D Scan mode (when ARSession provides coverageTex), subtly brighten already-captured spots
        float cov = coverageTex.sample(s, in.texCoord).r;
        if (cov > 0.25) {
            col = mix(col, float3(0.95, 0.98, 1.0), smoothstep(0.25, 0.85, cov) * 0.20);
        }
        return float4(col, 1.0);
    }

    // Standard Camera Feed YCbCr -> RGB
    float y = texY.sample(s, in.texCoord).r;
    float2 cbcr = texCbCr.sample(s, in.texCoord).rg;
    const float4x4 ycbcrToRGB = float4x4(
        float4(+1.0000, +1.0000, +1.0000, +0.0000),
        float4(+0.0000, -0.3441, +1.7720, +0.0000),
        float4(+1.4020, -0.7141, +0.0000, +0.0000),
        float4(-0.7010, +0.5291, -0.8860, +1.0000)
    );
    float3 rgb = (ycbcrToRGB * float4(y, cbcr.x, cbcr.y, 1.0)).rgb;

    // Live Quality Heatmap (0) & Blueprint Mask (1) overlaid directly on the photo scene
    if (overlayMode < 1.5 && isfinite(d) && d > 0.16 && d < 5.0) {
        float cov = coverageTex.sample(s, in.texCoord).r;

        // Crisp blueprint grid lines in screen space
        float2 px = in.viewUV * float2(160.0, 340.0);
        float gridX = smoothstep(0.08, 0.0, abs(fract(px.x) - 0.5));
        float gridY = smoothstep(0.08, 0.0, abs(fract(px.y) - 0.5));
        float diag = smoothstep(0.07, 0.0, abs(fract((px.x + px.y) * 0.35) - 0.5)) * 0.45;
        float pattern = clamp(max(gridX, gridY) * 0.55 + diag, 0.0, 1.0);

        if (cov < 0.08) {
            // UNSCANNED AREA: Bold cobalt blueprint veil + crisp grid
            float3 blueBase = float3(0.09, 0.36, 0.96);
            float3 blueGrid = float3(0.45, 0.78, 1.00);
            float3 tint = mix(blueBase, blueGrid, pattern);
            float pulse = 0.42 + 0.05 * sin(elapsed * 2.6 + d * 2.0);
            rgb = mix(rgb, tint, pulse);
        } else if (overlayMode < 0.5) {
            // QUALITY HEATMAP MODE: Shows progressive refinement as user re-scans an area
            if (cov < 0.38) {
                // ROUGH (Pass 1): Coral-red warning veil — needs slow follow-up pass & angle
                float t = (cov - 0.08) / 0.30;
                float3 roughTint = mix(float3(0.95, 0.24, 0.22), float3(0.98, 0.58, 0.16), t);
                rgb = mix(rgb, roughTint, mix(0.36, 0.26, t));
            } else if (cov < 0.72) {
                // MEDIUM / BUILDING: Warm amber clearing out cleanly toward Studio grade
                float t = (cov - 0.38) / 0.34;
                float3 midTint = mix(float3(0.98, 0.68, 0.16), float3(0.24, 0.88, 0.58), t);
                rgb = mix(rgb, midTint, mix(0.24, 0.04, t));
            } else if (cov < 0.78) {
                // Brief emerald frontier flash right as a surface locks into Studio grade
                float edge = 1.0 - abs(cov - 0.75) / 0.03;
                rgb = mix(rgb, float3(0.20, 0.94, 0.62), clamp(edge * 0.22, 0.0, 0.22));
            }
        } else if (cov < 0.65) {
            // BLUEPRINT-ONLY MODE: Fades blue out into real photo as coverage fills
            float t = (cov - 0.08) / 0.57;
            float3 tint = float3(0.28, 0.72, 1.00);
            rgb = mix(rgb, tint, mix(0.34, 0.04, t));
        }
    }

    return float4(clamp(rgb, 0.0, 1.0), 1.0);
}

// MARK: - Live Point Cloud Pass

vertex PointVertexOut pointCloudVertex(const device PointVertexIn* vertices [[buffer(0)]],
                                       constant SceneUniforms& scene [[buffer(1)]],
                                       uint vid [[vertex_id]]) {
    PointVertexIn v = vertices[vid];
    float4 world = float4(v.positionAndConfidence.xyz, 1.0);
    float4 clip = scene.viewProjection * world;

    float dist = max(0.25, distance(scene.cameraPosAndTime.xyz, v.positionAndConfidence.xyz));
    float size = clamp(v.colorAndSize.w * (1.8 / dist), 3.0, 10.0);

    PointVertexOut out;
    out.position = clip;
    out.color = float4(v.colorAndSize.rgb, 1.0);
    out.pointSize = size;
    out.confidence = v.positionAndConfidence.w;
    return out;
}

fragment float4 pointCloudFragment(PointVertexOut in [[stage_in]],
                                   float2 pointCoord [[point_coord]]) {
    float d = length(pointCoord - float2(0.5));
    if (d > 0.5) {
        discard_fragment();
    }
    float softEdge = smoothstep(0.5, 0.22, d);
    float3 tint = mix(float3(1.0, 0.45, 0.25), in.color.rgb, clamp(in.confidence * 1.15, 0.25, 1.0));
    return float4(tint, 0.88 * softEdge);
}

// MARK: - Live Mesh Wireframe & Quality Overlay Pass

vertex MeshOverlayVertexOut meshOverlayVertex(const device MeshOverlayVertexIn* vertices [[buffer(0)]],
                                              constant SceneUniforms& scene [[buffer(1)]],
                                              uint vid [[vertex_id]]) {
    MeshOverlayVertexIn v = vertices[vid];
    float4 world = float4(v.positionAndConfidence.xyz, 1.0);

    MeshOverlayVertexOut out;
    out.position = scene.viewProjection * world;
    out.worldPos = v.positionAndConfidence.xyz;
    out.normal = normalize(v.normalAndClass.xyz);
    out.confidence = v.positionAndConfidence.w;
    out.semanticClass = v.normalAndClass.w;

    uint corner = vid % 3;
    out.barycentric = float3(corner == 0 ? 1.0 : 0.0,
                             corner == 1 ? 1.0 : 0.0,
                             corner == 2 ? 1.0 : 0.0);
    return out;
}

fragment float4 meshOverlayFragment(MeshOverlayVertexOut in [[stage_in]],
                                    constant SceneUniforms& scene [[buffer(1)]]) {
    float minBary = min(in.barycentric.x, min(in.barycentric.y, in.barycentric.z));
    float wire = 1.0 - smoothstep(0.0, 0.065, minBary);

    float c = clamp(in.confidence, 0.0, 1.0);
    float3 lowColor = float3(0.98, 0.55, 0.18);
    float3 highColor = float3(0.24, 0.90, 0.65);
    float3 fillColor = mix(lowColor, highColor, c);

    float haloBoost = 0.0;
    if (scene.haloCenterAndRadius.w > 0.01) {
        float distToHalo = distance(in.worldPos, scene.haloCenterAndRadius.xyz);
        if (distToHalo <= scene.haloCenterAndRadius.w) {
            float pulse = 0.5 + 0.5 * sin(scene.cameraPosAndTime.w * 4.0);
            fillColor = mix(fillColor, scene.haloColorAndMode.rgb, 0.55 + 0.25 * pulse);
            haloBoost = 0.25;
        }
    }

    float3 viewDir = normalize(scene.cameraPosAndTime.xyz - in.worldPos);
    float fresnel = pow(1.0 - abs(dot(viewDir, in.normal)), 2.0);

    // High-contrast crisp wireframe so geometry is unmistakable in Mesh view
    float alpha = clamp(0.16 + wire * 0.68 + fresnel * 0.16 + haloBoost, 0.16, 0.88);
    float3 finalRGB = mix(fillColor, float3(0.96, 0.98, 1.0), wire * 0.72);
    return float4(finalRGB, alpha);
}

// MARK: - Camera Breadcrumb Trail & Target Reticle Pass

vertex SimpleLineVertexOut simpleLineVertex(const device SimpleLineVertexIn* vertices [[buffer(0)]],
                                            constant SceneUniforms& scene [[buffer(1)]],
                                            uint vid [[vertex_id]]) {
    SimpleLineVertexIn v = vertices[vid];
    SimpleLineVertexOut out;
    out.position = scene.viewProjection * float4(v.positionAndAlpha.xyz, 1.0);
    out.color = float4(v.color.rgb, v.positionAndAlpha.w);
    return out;
}

fragment float4 simpleLineFragment(SimpleLineVertexOut in [[stage_in]]) {
    return in.color;
}
