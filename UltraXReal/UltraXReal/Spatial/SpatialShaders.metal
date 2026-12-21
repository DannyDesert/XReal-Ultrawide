#include <metal_stdlib>
using namespace metal;

struct SpatialUniforms {
    float3x3 headRotation;     // head frame -> reference frame
    float2 displayHalfExtent;  // half extent of the display at distance 1
    float2 viewOrigin;         // view direction (tangents) at the top left pixel
    float2 viewSpan;           // change of it to the bottom right pixel
    float3 scanRotation;       // head rotation from the middle to the bottom row
    float offsetScale;         // scale of the lens offsets
    float3 planeCenter;        // middle of the screen, distance 1 = in front
    float3 planeRight;         // unit vector along the screen to the right
    float3 planeNormal;        // unit vector away from the user
    float screenRadius;        // radius of a curved screen; 0 = flat
};

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

// Fullscreen quad — triangle strip, 4 vertices, no vertex buffer needed
vertex VertexOut spatialVertex(uint vertexID [[vertex_id]]) {
    float2 positions[4] = {
        float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1)
    };
    float2 texCoords[4] = {
        float2(0, 1), float2(1, 1), float2(0, 0), float2(1, 0)
    };

    VertexOut out;
    out.position = float4(positions[vertexID], 0, 1);
    out.texCoord = texCoords[vertexID];
    return out;
}

// Catmull-Rom filter in 9 bilinear taps. Unlike plain bilinear sampling, text does not
// alternate between sharp and blurred while the display moves by fractions of a pixel.
static float3 sampleSharp(texture2d<float> tex, sampler s, float2 uv) {
    float2 size = float2(tex.get_width(), tex.get_height());
    float2 pos = uv * size;
    float2 center = floor(pos - 0.5) + 0.5;
    float2 f = pos - center;

    float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
    float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
    float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
    float2 w3 = f * f * (-0.5 + 0.5 * f);
    float2 w12 = w1 + w2;

    float2 uvs[3] = { (center - 1.0) / size, (center + w2 / w12) / size, (center + 2.0) / size };
    float2 weights[3] = { w0, w12, w3 };

    float3 color = 0.0;
    for (int y = 0; y < 3; y++) {
        for (int x = 0; x < 3; x++) {
            color += tex.sample(s, float2(uvs[x].x, uvs[y].y)).rgb * weights[x].x * weights[y].y;
        }
    }
    return saturate(color);
}

// Casts a view ray per pixel onto the display, a plane at distance 1 that is fixed in
// space. Frames are x forward, y right, z down.
fragment float4 spatialFragment(
    VertexOut in [[stage_in]],
    texture2d<float> canvasTexture [[texture(0)]],
    texture2d<float> lensOffsets [[texture(1)]],
    constant SpatialUniforms &uniforms [[buffer(0)]]
) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);

    // Direction in which the glasses show this pixel: their measured pinhole model plus the
    // lens offsets, whose grid points lie exactly on the display corners and edges.
    // Interpolated here, since not every GPU filters 32-bit textures.
    float2 last = float2(lensOffsets.get_width(), lensOffsets.get_height()) - 1.0;
    float2 g = saturate(in.texCoord) * last;
    float2 cell = min(floor(g), last - 1.0);
    float2 f = g - cell;
    uint2 i = uint2(cell);
    float2 offset = mix(mix(lensOffsets.read(i).xy, lensOffsets.read(i + uint2(1, 0)).xy, f.x),
                        mix(lensOffsets.read(i + uint2(0, 1)).xy, lensOffsets.read(i + uint2(1, 1)).xy, f.x), f.y);
    float2 view = uniforms.viewOrigin + in.texCoord * uniforms.viewSpan + offset * uniforms.offsetScale;
    // Each row appears a little later than the one above it: turn the ray by the head
    // rotation until then (small angle, so a cross product is enough)
    float3 local = float3(1.0, view.x, view.y);
    local += cross(uniforms.scanRotation * (in.texCoord.y * 2.0 - 1.0), local);
    float3 ray = uniforms.headRotation * local;

    // Where the ray meets the screen, in screen coordinates (z down is the same for all)
    float facing;
    float2 hit;
    float radius = uniforms.screenRadius;
    if (radius > 0.0) {
        // Curved: an upright cylinder whose axis lies behind the screen; the user is inside.
        // The position across the screen is the length along the arc.
        float2 axis = (uniforms.planeCenter - uniforms.planeNormal * radius).xy;
        float2 flat = ray.xy;
        float a = dot(flat, flat);
        float b = dot(flat, axis);
        float root = b * b - a * (dot(axis, axis) - radius * radius);
        float t = (b + sqrt(max(root, 0.0))) / max(a, 1e-8);
        float2 fromAxis = flat * t - axis;
        float angle = atan2(dot(fromAxis, uniforms.planeRight.xy), dot(fromAxis, uniforms.planeNormal.xy));
        facing = (root > 0.0 && a > 1e-8) ? t : -1.0;
        hit = float2(radius * angle, ray.z * t - uniforms.planeCenter.z);
    } else {
        facing = dot(ray, uniforms.planeNormal);
        float3 point = ray * (dot(uniforms.planeCenter, uniforms.planeNormal) / max(facing, 1e-4));
        float3 onScreen = point - uniforms.planeCenter;
        hit = float2(dot(onScreen, uniforms.planeRight), onScreen.z);
    }
    float2 uv = hit / uniforms.displayHalfExtent * 0.5 + 0.5;
    float2 dx = dfdx(uv);
    float2 dy = dfdy(uv);

    // Fade the border over a few pixels instead of cutting it off, so it does not flicker
    float2 pixel = max(sqrt(dx * dx + dy * dy), 1e-6);
    float2 inside = min(uv, 1.0 - uv) / pixel;
    float coverage = smoothstep(0.0, 4.0, min(inside.x, inside.y));
    if (facing <= 0.0 || coverage <= 0.0) {
        return float4(0, 0, 0, 1);
    }

    float2 footprint = pixel * float2(canvasTexture.get_width(), canvasTexture.get_height());
    float3 color;
    if (max(footprint.x, footprint.y) > 1.2) {
        // More canvas than glasses pixels: weighted average over the area of about two
        // output pixels, so that thin lines keep their brightness at every position
        float total = 0.0;
        color = 0.0;
        for (int y = 0; y < 4; y++) {
            for (int x = 0; x < 4; x++) {
                float2 o = (float2(x, y) - 1.5) * 0.45;
                float w = exp(-dot(o, o) * 4.0);
                color += canvasTexture.sample(s, uv + o.x * dx + o.y * dy).rgb * w;
                total += w;
            }
        }
        color /= total;
    } else {
        color = sampleSharp(canvasTexture, s, uv);
    }
    return float4(color * coverage, 1.0);
}
