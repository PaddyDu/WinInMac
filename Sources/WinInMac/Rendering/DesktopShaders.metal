#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

struct QuadUniforms {
    float2 scale;
    float2 offset;
    float2 uvOrigin;
    float2 uvSize;
};

vertex VertexOut desktopVertexShader(uint vertexID [[vertex_id]],
                                     constant QuadUniforms& uniforms [[buffer(0)]]) {
    const float2 positions[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    const float2 texCoords[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };

    VertexOut out;
    out.position = float4(positions[vertexID] * uniforms.scale + uniforms.offset, 0.0, 1.0);
    out.texCoord = uniforms.uvOrigin + texCoords[vertexID] * uniforms.uvSize;
    return out;
}

fragment float4 desktopFragmentShader(VertexOut in [[stage_in]],
                                      texture2d<float> desktopTexture [[texture(0)]]) {
    constexpr sampler texSampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float4 color = desktopTexture.sample(texSampler, in.texCoord);
    return float4(color.rgb, 1.0);
}
