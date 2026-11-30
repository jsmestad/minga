/// Minga CoreText line renderer — Metal shaders (MSL 3.1).
///
/// Renders pre-rasterized line textures as textured quads. Each instance
/// is one screen line (or background rect or cursor overlay). Much simpler
/// than the cell-grid shaders since CoreText handles all glyph layout.
///
/// Three passes:
/// 1. Background fill: solid color quads (one per line or background run)
/// 2. Line texture blit: textured quads sampling pre-rendered CTLine textures
/// 3. Cursor overlay: solid color quad (block/beam/underline)

#include <metal_stdlib>
using namespace metal;

// ── Shared types ──────────────────────────────────────────────────────────────

/// Per-quad instance data for background and cursor passes.
struct QuadInstance {
    /// Position in pixels (top-left corner).
    float2 position;
    /// Size in pixels (width, height).
    float2 size;
    /// Fill color (RGB, 0..1).
    float3 color;
    /// Alpha (1.0 for opaque fills, < 1.0 for blended overlays).
    float alpha;
    uint paint;
    /// Offset of the drawn quad inside the quad its paint fills, for a quad cut by a clip. A fold mark is cut only
    /// vertically, so `x` carries its turn in radians instead (see `foldMarkDistance`).
    float2 paintOffset;
};

// Shared with QuadPaint in CoreTextMetalRenderer.swift.
enum QuadPaint : uint { Solid, Wave, Dots, ErrorSign, WarningSign, Capsule, FoldMark };

/// Inset in points between the fold mark's farthest corner and the edges of its quad, so the anti-aliased edge is never cut.
constant float foldTriangleInset = 1.0;
/// Short side over long side of the fold mark's triangle.
constant float foldTriangleAspect = 0.75;

/// Signed distance from `p` to the triangle `a b c`, negative inside (Inigo Quilez's exact form).
inline float triangleDistance(float2 p, float2 a, float2 b, float2 c) {
    float2 e0 = b - a, e1 = c - b, e2 = a - c;
    float2 v0 = p - a, v1 = p - b, v2 = p - c;
    float2 q0 = v0 - e0 * clamp(dot(v0, e0) / dot(e0, e0), 0.0, 1.0);
    float2 q1 = v1 - e1 * clamp(dot(v1, e1) / dot(e1, e1), 0.0, 1.0);
    float2 q2 = v2 - e2 * clamp(dot(v2, e2) / dot(e2, e2), 0.0, 1.0);
    float s = sign(e0.x * e2.y - e0.y * e2.x);
    float2 d = min(min(float2(dot(q0, q0), s * (v0.x * e0.y - v0.y * e0.x)),
                       float2(dot(q1, q1), s * (v1.x * e1.y - v1.y * e1.x))),
                   float2(dot(q2, q2), s * (v2.x * e2.y - v2.y * e2.x)));
    return -sqrt(d.x) * sign(d.y);
}

/// Distance from the fold mark's turning point to its farthest corner, as a share of the triangle's long side; matches
/// `foldMarkReach` in CoreTextMetalRenderer.swift. The ▸'s corners sit at (-0.3, ±0.5) and (0.45, 0) of the long side.
constant float foldMarkReach = 0.58309518948;

/// The fold mark: ▸ turned clockwise by `turn` radians about its turning point at the centre of a square quad, so a
/// quarter turn is ▾. The turning point sits 0.1 of the short side behind ▸'s box centre, the nudge that makes a
/// resting ▸ and ▾ look centred, so the turn starts on the resting ▸ and lands on the resting ▾. The quad's side
/// fixes the triangle's size.
inline float foldMarkDistance(float2 p, float quadSide, float turn) {
    float lng = (quadSide * 0.5 - foldTriangleInset) / foldMarkReach;
    float shrt = lng * foldTriangleAspect;
    float2 q = p - float2(quadSide * 0.5);
    float c = cos(turn), s = sin(turn);
    // Turn the point back into ▸'s frame rather than turning the triangle.
    q = float2(c * q.x + s * q.y, -s * q.x + c * q.y);
    return triangleDistance(q, float2(-0.4 * shrt, -0.5 * lng), float2(0.6 * shrt, 0.0), float2(-0.4 * shrt, 0.5 * lng));
}

/// Per-line instance data for the texture blit pass.
struct LineInstance {
    /// Position in pixels (top-left corner of the line).
    float2 position;
    /// Size in pixels (texture width, texture height).
    float2 size;
    /// UV origin and size (for partial texture sampling).
    float2 uv_origin;
    float2 uv_size;
    /// Opacity; below 1 only while a fold's capsule and count fade.
    float alpha;
};

/// Uniforms shared across all passes.
struct CTUniforms {
    float2 viewport_size;
    /// Pixel offset for smooth scrolling.
    float2 scroll_offset;
};

/// Unit quad vertices: 2 triangles forming a rectangle (CCW winding).
constant float2 quadPositions[6] = {
    float2(0, 0), float2(1, 0), float2(0, 1),
    float2(1, 0), float2(1, 1), float2(0, 1)
};

/// Convert pixel coordinates to NDC with top-left origin.
inline float2 pixelToNDC(float2 pixel, float2 viewport) {
    return float2(
        (pixel.x / viewport.x) * 2.0 - 1.0,
        1.0 - (pixel.y / viewport.y) * 2.0
    );
}

/// Convert sRGB-encoded color to linear for correct blending.
inline float3 srgbToLinear(float3 c) {
    return mix(pow((c + 0.055) / 1.055, float3(2.4)),
               c / 12.92,
               step(c, float3(0.04045)));
}

// ── Background fill pass ──────────────────────────────────────────────────────

/// Per-draw-call parameters for the background/cursor pass.
/// Bound at fragment buffer(0). Non-cursor draws set cornerRadius = 0.
struct BgParams {
    float cornerRadius;
    float scale;
};

struct BgVertexOut {
    float4 position [[position]];
    float3 color;
    float alpha;
    float2 localPos;    // [0,1] UV within the quad (for SDF)
    float2 quadSize;    // quad size in pixels (for SDF)
    uint paint [[flat]];
    float2 paintOffset [[flat]];
};

vertex BgVertexOut ct_bg_vertex(
    uint vertex_id [[vertex_id]],
    uint instance_id [[instance_id]],
    constant QuadInstance* quads [[buffer(0)]],
    constant CTUniforms& uniforms [[buffer(1)]]
) {
    constant QuadInstance& quad = quads[instance_id];
    float2 pos = quadPositions[vertex_id];
    float2 pixel_pos = quad.position + pos * quad.size - uniforms.scroll_offset;

    BgVertexOut out;
    out.position = float4(pixelToNDC(pixel_pos, uniforms.viewport_size), 0.0, 1.0);
    out.color = quad.color;
    out.alpha = quad.alpha;
    out.localPos = pos;         // unit quad UV, interpolates to [0,1]
    out.quadSize = quad.size;   // pixel size, constant across quad vertices
    out.paint = quad.paint;
    out.paintOffset = quad.paintOffset;
    return out;
}

fragment float4 ct_bg_fragment(
    BgVertexOut in [[stage_in]],
    constant BgParams& params [[buffer(0)]]
) {
    float3 linearColor = srgbToLinear(in.color);
    float alpha = in.alpha;

    if (in.paint != Solid) {
        float2 point = (in.localPos * in.quadSize + in.paintOffset) / params.scale;
        float distance;
        if (in.paint == FoldMark) {
            // The turn rides in paintOffset.x; the quad is never cut sideways, so only y offsets the paint.
            point = (in.localPos * in.quadSize + float2(0.0, in.paintOffset.y)) / params.scale;
            distance = foldMarkDistance(point, in.quadSize.x / params.scale, in.paintOffset.x);
        } else if (in.paint == Wave) {
            float wave = 1.5 + 0.72 * sin(point.x * 1.5707963);
            distance = abs(point.y - wave) - 0.55;
        } else if (in.paint == Dots) {
            float dotX = fmod(point.x, 3.0) - 1.5;
            distance = length(float2(dotX, point.y - 1.5)) - 0.65;
        } else if (in.paint == Capsule) {
            // A pill filling an unclipped quad: its radius is half its shorter side, so a capsule narrowed
            // below its height while a fold opens stays round instead of losing its ends.
            float2 size = in.quadSize / params.scale;
            float r = min(size.x, size.y) * 0.5;
            float2 d = abs(point - size * 0.5) - (size * 0.5 - float2(r));
            distance = length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - r;
        } else {
            float2 halfSize = float2(in.quadSize.x / params.scale * 0.5, 6.0);
            float2 d = abs(point - halfSize) - (halfSize - 1.5);
            distance = length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - 1.5;
            if (in.paint == WarningSign) {
                distance = max(distance, -distance - 1.5);
            }
        }
        alpha *= 1.0 - smoothstep(-0.5, 0.5, distance * params.scale);
    }

    if (params.cornerRadius > 0.0) {
        // SDF rounded rectangle in pixel space.
        float2 pixelPos = in.localPos * in.quadSize;
        float2 halfSize = in.quadSize * 0.5;
        float r = params.cornerRadius;

        // Signed distance from rounded rect boundary (negative = inside).
        float2 d = abs(pixelPos - halfSize) - (halfSize - float2(r));
        float dist = length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - r;

        // 1px anti-aliased edge (subpixel on Retina).
        alpha *= 1.0 - smoothstep(-0.5, 0.5, dist);
    }

    // Premultiplied alpha output.
    return float4(linearColor * alpha, alpha);
}

// ── Line texture blit pass ────────────────────────────────────────────────────

struct LineVertexOut {
    float4 position [[position]];
    float2 tex_coord;
    float alpha [[flat]];
};

vertex LineVertexOut ct_line_vertex(
    uint vertex_id [[vertex_id]],
    uint instance_id [[instance_id]],
    constant LineInstance* lines [[buffer(0)]],
    constant CTUniforms& uniforms [[buffer(1)]]
) {
    constant LineInstance& line = lines[instance_id];
    float2 pos = quadPositions[vertex_id];
    float2 pixel_pos = line.position + pos * line.size - uniforms.scroll_offset;

    LineVertexOut out;
    out.position = float4(pixelToNDC(pixel_pos, uniforms.viewport_size), 0.0, 1.0);
    out.tex_coord = line.uv_origin + pos * line.uv_size;
    out.alpha = line.alpha;
    return out;
}

/// Fragment shader for line texture blitting.
/// The line texture is premultiplied BGRA with transparent background.
/// Alpha blending composites it over the background quads.
fragment float4 ct_line_fragment(
    LineVertexOut in [[stage_in]],
    texture2d<float> line_texture [[texture(0)]]
) {
    constexpr sampler s(mag_filter::nearest, min_filter::nearest, address::clamp_to_edge);
    float4 texel = line_texture.sample(s, in.tex_coord);
    // Already premultiplied, so opacity scales every channel.
    return texel.a < 0.005 ? float4(0.0) : texel * in.alpha;
}

// ── Cursor overlay pass ───────────────────────────────────────────────────────
// Reuses the background pass shaders (ct_bg_vertex / ct_bg_fragment).
// The cursor is just a colored quad drawn after the text.
