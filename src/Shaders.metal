/*
The sample app's shaders.
*/

#include <metal_stdlib>
#include <simd/simd.h>

// Include header shared between this Metal shader code and C code executing Metal API commands. 
#import "ShaderTypes.h"

using namespace metal;

typedef struct {
    float2 position [[attribute(kVertexAttributePosition)]];
    float2 texCoord [[attribute(kVertexAttributeTexcoord)]];
} ImageVertex;

typedef struct {
    float2 position;
    float2 texCoord;
} DepthVertex;

typedef struct {
    float4 position [[position]];
    float2 texCoordCamera;
    float2 texCoordScene;
} DepthColorInOut;

typedef struct {
    float2 rectMin;
    float2 rectMax;
    float edgeThickness;
    uint enabled;
} ROIOverlayUniforms;

// Vertex function for depth color rendering.
vertex DepthColorInOut depthColorVertexTransform(const device DepthVertex* cameraVertices [[ buffer(0) ]],
                                                 const device DepthVertex* sceneVertices [[ buffer(1) ]],
                                                 unsigned int vid [[ vertex_id ]]) {
    DepthColorInOut out;

    const device DepthVertex& cv = cameraVertices[vid];
    const device DepthVertex& sv = sceneVertices[vid];

    out.position = float4(cv.position, 0.0, 1.0);
    out.texCoordCamera = cv.texCoord;
    out.texCoordScene = sv.texCoord;

    return out;
}

half3 smoothColorStep(half3 startColor, half3 endColor, float value, float startValue, float endValue) {
    float t = clamp((value - startValue) / (endValue - startValue), 0.0, 1.0);
    t = t * t * (3.0 - 2.0 * t);
    return mix(startColor, endColor, half(t));
}

half3 depthColorRamp(float depthMeters) {
    float cm = clamp(depthMeters * 100.0, 0.0, 100.0);

    const half3 c0 = half3(0.35h, 0.00h, 0.00h); // 0 cm   dark red
    const half3 c1 = half3(1.00h, 0.00h, 0.00h); // 10 cm  red
    const half3 c2 = half3(1.00h, 0.45h, 0.00h); // 20 cm  orange
    const half3 c3 = half3(1.00h, 0.90h, 0.00h); // 30 cm  yellow
    const half3 c4 = half3(0.00h, 0.82h, 0.22h); // 40 cm  green
    const half3 c5 = half3(0.35h, 0.92h, 1.00h); // 50 cm  cyan/light blue
    const half3 c6 = half3(0.10h, 0.40h, 1.00h); // 60 cm  blue
    const half3 c7 = half3(0.30h, 0.18h, 0.75h); // 70 cm  indigo
    const half3 c8 = half3(0.62h, 0.24h, 0.86h); // 80 cm  purple
    const half3 c9 = half3(0.42h, 0.08h, 0.62h); // 90 cm  deeper purple
    const half3 c10 = half3(0.22h, 0.00h, 0.34h); // 100 cm dark purple

    if (cm < 10.0) { return smoothColorStep(c0, c1, cm, 0.0, 10.0); }
    if (cm < 20.0) { return smoothColorStep(c1, c2, cm, 10.0, 20.0); }
    if (cm < 30.0) { return smoothColorStep(c2, c3, cm, 20.0, 30.0); }
    if (cm < 40.0) { return smoothColorStep(c3, c4, cm, 30.0, 40.0); }
    if (cm < 50.0) { return smoothColorStep(c4, c5, cm, 40.0, 50.0); }
    if (cm < 60.0) { return smoothColorStep(c5, c6, cm, 50.0, 60.0); }
    if (cm < 70.0) { return smoothColorStep(c6, c7, cm, 60.0, 70.0); }
    if (cm < 80.0) { return smoothColorStep(c7, c8, cm, 70.0, 80.0); }
    if (cm < 90.0) { return smoothColorStep(c8, c9, cm, 80.0, 90.0); }
    return smoothColorStep(c9, c10, cm, 90.0, 100.0);
}

// Depth color fragment function.
fragment half4 depthColorFragmentShader(DepthColorInOut in [[ stage_in ]],
depth2d<float, access::sample> arDepthTexture [[ texture(0) ]],
texture2d<uint> arDepthConfidence [[ texture(1) ]],
constant ROIOverlayUniforms& overlay [[ buffer(0) ]])
{
    // Create an object to sample textures.
    constexpr sampler s(address::clamp_to_edge, filter::linear);

    // Sample this pixel's depth value.
    float depth = arDepthTexture.sample(s, in.texCoordCamera);

    // Use confidence to dim low-quality depth samples.
    uint confidence = arDepthConfidence.sample(s, in.texCoordCamera).x;
    const float confidenceScale = confidence == 0 ? 0.35 : (confidence == 1 ? 0.7 : 1.0);

    half3 depthColor = depthColorRamp(depth) * half(confidenceScale);

    if (overlay.enabled != 0u) {
        float2 uv = in.texCoordCamera;
        bool insideRect = uv.x >= overlay.rectMin.x && uv.x <= overlay.rectMax.x &&
                          uv.y >= overlay.rectMin.y && uv.y <= overlay.rectMax.y;
        if (insideRect) {
            float distToEdge = min(min(uv.x - overlay.rectMin.x, overlay.rectMax.x - uv.x),
                                   min(uv.y - overlay.rectMin.y, overlay.rectMax.y - uv.y));
            if (distToEdge <= overlay.edgeThickness) {
                depthColor = mix(depthColor, half3(1.0h, 1.0h, 1.0h), 0.6h);
            }
        }
    }

    return half4(depthColor, 1.0h);
}

