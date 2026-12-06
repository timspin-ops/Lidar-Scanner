#include <metal_stdlib>
using namespace metal;

// All structs shared with Swift strictly use float4 / float4x4 for identical 16-byte alignment.

struct CameraUniforms {
    float4 uvRow0; // (a, c, tx, 0)
    float4 uvRow1; // (b, d, ty, 0)
};

struct SceneUniforms {
    float4x4 viewProjection;
    float4 cameraPosAndTime; // xyz = camera world pos, w = elapsed seconds
    float4 haloCenterAndRadius; // xyz = target/heal center, w = radius (<= 0 disables)
    float4 haloColorAndMode; // rgb = color, w = mode (0 = object reticle, 1 = heal sphere)
};

struct CameraVertexOut {
    float4 position [[position]];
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

// MARK: - Camera Feed Background Pass

vertex CameraVertexOut cameraBackgroundVertex(uint vid [[vertex_id]],
                                              constant CameraUniforms& u [[buffer(0)]]) {
    // Fullscreen triangle strip: (-1,-1), (1,-1), (-1,1), (1,1)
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
    out.texCoord = mappedUV;
    return out;
}

fragment float4 cameraBackgroundFragment(CameraVertexOut in [[stage_in]],
                                         texture2d<float, access::sample> capturedImageTextureY [[texture(0)]],
                                         texture2d<float, access::sample> capturedImageTextureCbCr [[texture(1)]]) {
    constexpr sampler s(address::clamp_to_edge, filter::linear);
    float y = capturedImageTextureY.sample(s, in.texCoord).r;
    float2 cbcr = capturedImageTextureCbCr.sample(s, in.texCoord).rg;

    const float4x4 ycbcrToRGB = float4x4(
        float4(+1.0000, +1.0000, +1.0000, +0.0000),
        float4(+0.0000, -0.3441, +1.7720, +0.0000),
        float4(+1.4020, -0.7141, +0.0000, +0.0000),
        float4(-0.7010, +0.5291, -0.8860, +1.0000)
    );
    float4 ycbcr = float4(y, cbcr.x, cbcr.y, 1.0);
    return float4((ycbcrToRGB * ycbcr).rgb, 1.0);
}

// MARK: - Live Point Cloud Pass

vertex PointVertexOut pointCloudVertex(const device PointVertexIn* vertices [[buffer(0)]],
                                       constant SceneUniforms& scene [[buffer(1)]],
                                       uint vid [[vertex_id]]) {
    PointVertexIn v = vertices[vid];
    float4 world = float4(v.positionAndConfidence.xyz, 1.0);
    float4 clip = scene.viewProjection * world;

    float dist = max(0.25, distance(scene.cameraPosAndTime.xyz, v.positionAndConfidence.xyz));
    float size = clamp(v.colorAndSize.w * (1.8 / dist), 3.0, 11.0);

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
    float softEdge = smoothstep(0.5, 0.25, d);
    float3 tint = mix(float3(1.0, 0.45, 0.25), in.color.rgb, clamp(in.confidence * 1.15, 0.2, 1.0));
    return float4(tint, 0.88 * softEdge);
}

// MARK: - Live Mesh Coverage & Quality Overlay Pass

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
    // Edge wireframe highlight using barycentric coordinates
    float minBary = min(in.barycentric.x, min(in.barycentric.y, in.barycentric.z));
    float wire = 1.0 - smoothstep(0.0, 0.045, minBary);

    // Color ramp by coverage confidence: coral/amber (needs more frames) -> emerald/cyan (solid)
    float c = clamp(in.confidence, 0.0, 1.0);
    float3 lowColor = float3(0.98, 0.42, 0.24);
    float3 midColor = float3(0.96, 0.78, 0.22);
    float3 highColor = float3(0.13, 0.86, 0.78);
    float3 fillColor = c < 0.5
        ? mix(lowColor, midColor, c * 2.0)
        : mix(midColor, highColor, (c - 0.5) * 2.0);

    // Subtle scanline pulse inside heal sphere or target reticle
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

    float alpha = clamp(0.14 + wire * 0.34 + fresnel * 0.14 + haloBoost, 0.08, 0.70);
    float3 finalRGB = mix(fillColor, float3(0.92, 0.99, 1.0), wire * 0.55);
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
