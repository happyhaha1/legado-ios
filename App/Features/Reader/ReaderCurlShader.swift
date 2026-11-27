//
//  ReaderCurlShader.swift
//  Legado
//
//  The page turn's Metal shader, compiled at runtime on the device the first time a turn runs.
//  It lives as source so the app builds without the Metal toolchain (an optional Xcode component)
//  and on any machine; the runtime compiler ships with every iOS. See ReaderCurlAnimation.swift.
//
//  Adapted from Sheafs' `PageFlipShader.source`
//  (Sheafs/Reader/PageFlip/PageFlipShader.swift, commit 9f7961aae5b0803256772d030a1934d96ecfd77a,
//  https://github.com/kad-air/sheafs): the inverse-mapping fragment pass, the two-phase cylinder
//  bend, the ghost back, the shading and the cast shadow. Reworked here to draw from two whole-page
//  atlas textures through uniform UV rectangles (so a spread's halves need no cropped copies) and
//  to drop Sheafs' tabletop/base layer, which the reader does not have.
//
//  MIT License
//
//  Copyright (c) 2026 Sheafs contributors
//  Copyright (c) 2026 Legado iOS contributors
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//

/// The turn's fragment source. Field order must match `ReaderCurlUniforms` in
/// ReaderCurlAnimation.swift exactly: all floats, so the two layouts agree byte for byte.
enum ReaderCurlShader {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    // The page turn, drawn by inverse mapping: for every pixel, which point of the flat leaf (if
    // any) lies over it, given the leaf's shape from `ReaderCurlShape` (flat to `flat`, bent
    // around a cylinder of `radius`, the rest turned over on top). Candidates are tested
    // nearest-first: the part already turned over, the far side of the bend (the leaf's back),
    // the near side (its front), then the part still lying flat; whatever is left shows the page
    // underneath. All lengths are points.
    struct CurlUniforms {
        float viewWidth, viewHeight, scale;
        float leafX, leafY, leafWidth, leafHeight;   // the leaf's frame when flat, window points
        float hinge, flip;                           // hinge x; +1 the leaf extends right of it, -1 left
        float fold, radius, tilt, grabY;              // where the sheet leaves the surface, the bend's radius, axis tilt, held row (leaf-local)
        float backMode;                              // 0 = ghost back (a one-sided page), 1 = a printed back, 2 = blank paper
        float frontX, frontY, frontW, frontH, frontMirror;   // the leaf's printed face in the front atlas
        float backX, backY, backW, backH, backMirror;        // the page that lands face up, in the back atlas
        float under0X, under0Y, under0Width, under0Height, under0On;
        float under1X, under1Y, under1Width, under1Height, under1On;
        float under0UX, under0UY, under0UW, under0UH;
        float under1UX, under1UY, under1UW, under1UH;
        float paperR, paperG, paperB, isDark;
        // 0 draws the bend, 1 the old page exactly as it was, 2 the new page exactly as it will
        // be. The endpoints are drawn straight from a whole-page atlas, so the first frame a
        // turn presents and the frame it ends on can never be a half-bent leaf or a page it is
        // replacing.
        float flatMode;
    };

    struct CurlVertexOut {
        float4 position [[position]];
    };

    vertex CurlVertexOut curlVertex(uint vid [[vertex_id]]) {
        // One triangle that covers the view.
        float2 p = float2(vid == 2 ? 3.0 : -1.0, vid == 1 ? 3.0 : -1.0);
        CurlVertexOut out;
        out.position = float4(p, 0, 1);
        return out;
    }

    constexpr sampler curlSampler(address::clamp_to_edge, filter::linear);

    // Soft inside test for a sheet point: 1 well inside the leaf, 0 outside, feathered over ~1 pt.
    static float coverage(float2 s, float w, float h) {
        float d = min(min(s.x, w - s.x), min(s.y, h - s.y));
        return smoothstep(-0.6, 0.6, d);
    }

    // How far outside the leaf a sheet point is (0 inside).
    static float overhang(float2 s, float w, float h) {
        return max(0.0, -min(min(s.x, w - s.x), min(s.y, h - s.y)));
    }

    // The leaf's printed face: the sheet from the hinge out to the free edge, mapped onto the
    // face's rectangle in the front atlas (mirrored when the leaf extends to the left).
    static half3 sampleFront(texture2d<half> front, float2 s, half3 paper, constant CurlUniforms &u) {
        float t = s.x / max(1.0, u.leafWidth);
        float x = u.frontMirror > 0.5 ? 1.0 - t : t;
        float y = s.y / max(1.0, u.leafHeight);
        if (x < 0.0 || x > 1.0 || y < 0.0 || y > 1.0) return paper;
        return front.sample(curlSampler, float2(u.frontX + x * u.frontW, u.frontY + y * u.frontH)).rgb;
    }

    // The back of the leaf: the page that lands face up on the other side, or, for a single page
    // (a sheet printed on one side), blank paper with the front showing through faintly.
    static half3 sampleBack(texture2d<half> front, texture2d<half> back, float2 s, half3 paper, constant CurlUniforms &u) {
        if (u.backMode > 1.5) return paper;
        if (u.backMode > 0.5) {
            float t = s.x / max(1.0, u.leafWidth);
            float x = u.backMirror > 0.5 ? 1.0 - t : t;
            float y = s.y / max(1.0, u.leafHeight);
            if (x < 0.0 || x > 1.0 || y < 0.0 || y > 1.0) return paper;
            return back.sample(curlSampler, float2(u.backX + x * u.backW, u.backY + y * u.backH)).rgb;
        }
        half3 through = sampleFront(front, s, paper, u);
        return mix(paper, through, half(0.11));
    }

    // The shadow the lifted leaf throws on the page beneath, beyond its silhouette, at a sheet
    // point (x = shade 0…1, y = the silhouette's height off the page). Seen from above, the
    // silhouette in this row is the crest of the bend if the sheet gets that far, and otherwise
    // its free edge, still rising; the shadow deepens and widens with that point's height off the
    // page, so it grows smoothly along the edge and through the turn.
    static float3 castShadow(float2 sheet, float2 pivot, float2 n, float2 t, float w, float h, float R) {
        if (R <= 0.01) return float3(0);
        float2 rel = sheet - pivot;
        float xi = dot(rel, n);
        float eta = dot(rel, t);
        // The stretch of sheet past the axis in this row: from the axis (or, near a corner, the
        // leaf's top or bottom edge) to the free edge (or the top or bottom edge).
        float2 axis = pivot + t * eta;
        float enter = 0, leave = n.x > 1e-4 ? (w - axis.x) / n.x : 1e6;
        if (abs(n.y) > 1e-4) {
            float top = -axis.y / n.y, bottom = (h - axis.y) / n.y;
            enter = max(enter, min(top, bottom));
            leave = min(leave, max(top, bottom));
        } else if (axis.y < 0 || axis.y > h) {
            leave = 0;
        }
        float rise = clamp(leave, 0.0, R * M_PI_F / 2) / R;
        float reach = R * sin(rise);              // the silhouette's distance past the axis
        float height = R * (1 - cos(rise));       // and its height off the page
        float there = clamp(R * rise - enter, 0.0, 1.0);
        float d = xi - reach;
        float strength = 0.38 * there * min(1.0, height / 16.0);
        if (xi <= 0 || strength <= 0) return float3(0, height, strength);
        if (d > 0) {
            float fall = 1 - smoothstep(0.0, height * 0.9 + 8.0, d);
            return float3(strength * fall * fall, height, strength);
        }
        return float3(0, height, strength);
    }

    // Like `coverage`, but feathered over `k` points each side: a shadow's soft outline.
    static float softCoverage(float2 s, float w, float h, float k) {
        float d = min(min(s.x, w - s.x), min(s.y, h - s.y));
        return smoothstep(-k, k, d);
    }

    // Lighting on the near side of the bend: matte paper turning away from an overhead light, so
    // it simply darkens toward the crest (on dark paper the bend catches a little light instead).
    static float shadeFront(float theta, float isDark) {
        float grazing = 1 - 0.26 * (1 - cos(theta));
        float dark = 1 + 0.18 * sin(theta);
        return mix(grazing, dark, isDark);
    }

    // The far side of the bend, seen from inside the curl: lit from above, so darkest at the crest
    // where it faces away and brightening steadily as it turns up, with the concave corner where it
    // meets the turned-over part kept a little in shadow (the same tone as the crease on that part).
    static float shadeBack(float theta, float isDark) {
        float k = clamp(-cos(theta), 0.0, 1.0);
        float corner = 1 - 0.07 * smoothstep(0.55, 1.0, k);
        float light = (0.72 + 0.28 * k) * corner;
        float dark = 1.14 - 0.14 * k;
        return mix(light, dark, isDark);
    }

    fragment half4 curlFragment(CurlVertexOut in [[stage_in]],
                                constant CurlUniforms &u [[buffer(0)]],
                                texture2d<half> front [[texture(0)]],
                                texture2d<half> back [[texture(1)]],
                                texture2d<half> under0 [[texture(2)]],
                                texture2d<half> under1 [[texture(3)]],
                                texture2d<half> atlas [[texture(4)]]) {
        float2 p = in.position.xy / u.scale;
        half3 paper = half3(u.paperR, u.paperG, u.paperB);
        if (u.flatMode > 0.5) {
            // The page as a whole, sampled texel for texel: the endpoint frames are exact copies
            // of the images the turn was given, whatever the bend would have shown there.
            float2 v = p / float2(u.viewWidth, u.viewHeight);
            return half4(atlas.sample(curlSampler, v).rgb, 1.0);
        }

        // This pixel in sheet coordinates (x along the sheet from the hinge, y down the page), then
        // relative to the curl's axis, which passes through (flat, grabY) tilted by `tilt`.
        float w = u.leafWidth, h = u.leafHeight, R = u.radius, a = u.fold;
        float2 sheet = float2(u.flip * (p.x - u.hinge), p.y - u.leafY);
        float2 pivot = float2(a, u.grabY);
        float2 n = float2(cos(u.tilt), sin(u.tilt));
        float2 t = float2(-n.y, n.x);
        float2 rel = sheet - pivot;
        float xi = dot(rel, n);    // distance past the axis, toward the free edge
        float eta = dot(rel, t);   // position along the axis
        float lift = min(1.0, 2 * R / 12.0); // how high the turned-over part floats: fades the shadows as it lands

        // What lies beneath the leaf: the page each half of the surface showed before, straight
        // from the whole-page atlases.
        half3 color = paper;
        if (u.under0On > 0.5 && p.x >= u.under0X && p.x < u.under0X + u.under0Width &&
            p.y >= u.under0Y && p.y < u.under0Y + u.under0Height) {
            color = under0.sample(curlSampler, float2(
                u.under0UX + (p.x - u.under0X) / u.under0Width * u.under0UW,
                u.under0UY + (p.y - u.under0Y) / u.under0Height * u.under0UH)).rgb;
        } else if (u.under1On > 0.5 && p.x >= u.under1X && p.x < u.under1X + u.under1Width &&
                   p.y >= u.under1Y && p.y < u.under1Y + u.under1Height) {
            color = under1.sample(curlSampler, float2(
                u.under1UX + (p.x - u.under1X) / u.under1Width * u.under1UW,
                u.under1UY + (p.y - u.under1Y) / u.under1Height * u.under1UH)).rgb;
        }

        // The part still lying flat, this side of the axis.
        if (xi <= 0) {
            float cov = coverage(sheet, w, h);
            if (cov > 0) color = mix(color, sampleFront(front, sheet, paper, u), half(cov));
        }

        // The shadow the lifted leaf throws on the page beneath, beyond its silhouette.
        float3 cast = castShadow(sheet, pivot, n, t, w, h, R);
        if (cast.x > 0) color *= half(1 - mix(cast.x, cast.x * 0.35, u.isDark));

        // The bend: near side (front) and far side (back) at the same screen column.
        if (R > 0.01 && xi > 0 && xi <= R) {
            float theta = asin(clamp(xi / R, 0.0, 1.0));
            float2 near = pivot + n * (R * theta) + t * eta;
            float cov = coverage(near, w, h);
            if (cov > 0) color = mix(color, sampleFront(front, near, paper, u) * half(shadeFront(theta, u.isDark)), half(cov));

            float theta2 = M_PI_F - theta;
            float2 far = pivot + n * (R * theta2) + t * eta;
            float over = overhang(far, w, h);
            if (over > 0 && over < 14) {
                float edgeShade = 0.26 * (1 - smoothstep(0.0, 14.0, over)) * lift;
                color *= half(1 - mix(edgeShade, edgeShade * 0.3, u.isDark));
            }
            float cov2 = coverage(far, w, h);
            if (cov2 > 0) {
                half3 b = sampleBack(front, back, far, paper, u) * half(shadeBack(theta2, u.isDark));
                color = mix(color, b, half(cov2));
            }
        }

        // The part already turned over, lying on top and heading back toward the hinge.
        if (xi <= 0) {
            float2 turned = pivot + n * (R * M_PI_F - xi) + t * eta;
            float over = overhang(turned, w, h);
            if (over > 0 && over < 14) {
                float edgeShade = 0.26 * (1 - smoothstep(0.0, 14.0, over)) * lift;
                color *= half(1 - mix(edgeShade, edgeShade * 0.3, u.isDark));
            }
            float cov = coverage(turned, w, h);
            if (cov > 0) {
                // A hint of the crease where the turned part meets the bend.
                float crease = R > 0.01 ? 1 - 0.07 * (1 - smoothstep(0.0, R * 0.9, -xi)) : 1;
                half3 b = sampleBack(front, back, turned, paper, u) * half(mix(crease, 1.0, u.isDark));
                color = mix(color, b, half(cov));
            }
        }

        return half4(color, 1);
    }
    """
}
