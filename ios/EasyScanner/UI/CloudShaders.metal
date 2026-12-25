#include <metal_stdlib>
using namespace metal;

// MARK: - Point cloud

struct CloudUniforms {
    float4x4 mvp;
    float pointSize;
};

struct CloudOut {
    float4 position [[position]];
    float size [[point_size]];
    float3 color;
};

vertex CloudOut cloudVertex(uint vid [[vertex_id]],
                            const device float3 *positions [[buffer(0)]],
                            const device uchar4 *colors [[buffer(1)]],
                            constant CloudUniforms &u [[buffer(2)]]) {
    CloudOut out;
    out.position = u.mvp * float4(positions[vid], 1.0);
    out.size = u.pointSize;
    out.color = float3(colors[vid].rgb) / 255.0;
    return out;
}

fragment float4 cloudFragment(CloudOut in [[stage_in]], float2 coord [[point_coord]]) {
    float2 c = coord - 0.5;
    if (dot(c, c) > 0.25) {
        discard_fragment();
    }
    return float4(in.color, 1.0);
}

// MARK: - Camera overlay

struct OverlayUniforms {
    float2 ax;
    float2 ay;
    float2 t;
    float2 view;
    float4 color;
    float halfWidth;
    float feather;
    uint stride;
    uint first;
};

struct OverlayOut {
    float4 position [[position]];
    float2 local;
    float len [[flat]];
};

// One instance is a segment with round ends (stride 4) or a dot (stride 2),
// read straight from the result's floats.
vertex OverlayOut overlayVertex(uint vid [[vertex_id]],
                                uint iid [[instance_id]],
                                const device float *data [[buffer(0)]],
                                constant OverlayUniforms &u [[buffer(1)]]) {
    uint base = u.first + iid * u.stride;
    float2 a = float2(data[base], data[base + 1]);
    float2 b = a;
    if (u.stride == 4) {
        b = float2(data[base + 2], data[base + 3]);
    }
    float2 pa = u.ax * a.x + u.ay * a.y + u.t;
    float2 pb = u.ax * b.x + u.ay * b.y + u.t;
    float2 d = pb - pa;
    float len = length(d);
    float2 dir = len > 0.0001 ? d / len : float2(1.0, 0.0);
    float2 normal = float2(-dir.y, dir.x);
    float r = u.halfWidth + u.feather;
    float along = (vid & 1) != 0 ? len + r : -r;
    float across = (vid & 2) != 0 ? r : -r;
    float2 p = pa + dir * along + normal * across;
    OverlayOut out;
    out.position = float4(p.x / u.view.x * 2.0 - 1.0, 1.0 - p.y / u.view.y * 2.0, 0.0, 1.0);
    out.local = float2(along, across);
    out.len = len;
    return out;
}

fragment float4 overlayFragment(OverlayOut in [[stage_in]], constant OverlayUniforms &u [[buffer(1)]]) {
    float x = in.local.x - clamp(in.local.x, 0.0, in.len);
    float d = length(float2(x, in.local.y));
    float coverage = clamp((u.halfWidth - d) / u.feather + 0.5, 0.0, 1.0);
    float alpha = u.color.a * coverage;
    return float4(u.color.rgb * alpha, alpha);
}
