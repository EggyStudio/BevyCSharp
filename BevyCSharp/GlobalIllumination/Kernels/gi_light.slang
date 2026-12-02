// Global illumination's light on the camera's picture, drawn over it once its opaque surfaces are
// lit and blended by adding, a surface's diffuse color times the indirect light reaching it, and
// the light from all around its gloss reflects.
//
// Bevy's lighting takes no indirect light from outside and lights a surface from all around as
// though the open sky stood over it, so on a camera this pass draws on, Bevy's ambient light and
// the camera's environment map are turned off in its uniforms once the pass is ready
// (views/around.rs), and the pass gives that light itself. Nothing is drawn that must be taken
// back, since a take-back of a light many times the one the pass gives leaves a rounding of it
// behind. The light global illumination's world probes hold is given where a cascade of probes
// holds the surface, the light reaching it read between the probes around it (bouncedAt), and
// across the last cascade's outer band and past it, the light from beyond the probes, a sky over a
// ground (distantAround) from the pass's own copy of the ambient light and the camera's map, each
// directional light adding its share of the ground's light as far as its shadow map lights the way
// along the surface's normal (sunAlong). What Bevy still draws from all around is worked out again
// from the camera's G-buffer as Bevy works it out and taken back, reading its uniforms as they
// stand, which hold nothing of its ambient term and its camera's map while the pass draws. The
// picture before tonemapping holds light as floats, so adding less than nothing takes it away. The
// probes' light is in the picture's units, the camera's exposure applied, and Bevy's is taken back
// times the exposure as Bevy applies it. The reflection of the light from all around is traced
// below a roughness of a half and read from the probes about the mirror way above it. Where the
// camera has Bevy's screen-space ambient occlusion, the light taken back is taken under it as
// Bevy's deferred lighting darkened its own (passAmbientOcclusion), so no more is taken back than
// Bevy gave, and the probes' light added and reflected is darkened by the same. A camera without it
// reads a single white texel under its name, which leaves the material's occlusion alone.
//
// Bevy's light probes are taken back as its lighting gives them, in the order of bevy_pbr 0.20's
// pbr_functions with the bridge's mend of its fallback (mended.rs). An irradiance volume's light
// comes first where a volume holds the surface, and the environment maps' diffuse light where none
// does, the reflection probes' blended with the camera's map, and the ambient term comes after
// either. A reflection probe's reflection is left as Bevy gave it, and the camera's map's share
// alone is given by the pass. The pass reads Bevy's light probes as bcs_pass reads them
// (bcs_pass_probes.slang), through three things bevy_pbr keeps public, `LightProbesBuffer` at the
// camera's `ViewLightProbesUniformOffset`, and `RenderViewLightProbes`' `binding_index_to_textures`
// for the reflection probes' cubes and the irradiance volumes' images, the first four of each,
// which the bridge binds among the pass's inputs (views/light_probes.rs). A Bevy past 0.20 is read
// against this again, since what is taken back mirrors its code. Taken back as the camera's map
// alone, a bay a reflection probe lights would keep its probe's light beside the light given, and a
// bay an irradiance volume lights would take the map's light back from a bay the volume's light
// alone had lit.
import bcs_pass;
import bcs_field;
import bcs_gi;
import bcs_glow;

Texture2D<uint4> gbuffer;
// Bevy's screen-space ambient occlusion, one a pixel of the window, or a single white texel where
// the camera has none.
Texture2D<float> ambient_occlusion;
Texture3D<float4> scene_field;
SamplerState scene_field_sampler;
StructuredBuffer<FieldInfo> scene_field_info;

// Each probe's six faces and its reach, every cascade, as gi_ambient.slang left them this frame, with
// the faces' light at the surfaces they are read for, which a pixel takes toward as a hit does.
Texture3D<float4> probe_cubes;
Texture3D<float4> probe_cubes_at;
Texture3D<float> probe_reach;

// Each probe's light along eight by eight directions, every cascade, a block of ten by ten texels a
// probe with a texel's border across the octahedron's edges (gi_ambient.slang), read filtered.
Texture3D<float4> probe_ways;
SamplerState probe_ways_sampler;

// The lights the probes are lit by, for the light from all around, and the small emissive surfaces
// carried as lights of their own, as many as the lights' fourth count says.
StructuredBuffer<GiLights> gi_lights;
StructuredBuffer<GlowLight> glow_lights;

// x: the probes along each side of a cascade. y: their spacing in cells. z: how many cascades of
// probes. w: unused.
uniform float4 probes;

// The field's colors, the way each cell's nearest face looks and its light, which a reflection that
// leaves the picture is shaded by (shadeHit).
Texture3D<float4> scene_albedo;
Texture3D<uint> scene_faces;
Texture3D<float4> scene_glow;

// The frame before's lit picture before tonemapping, which a reflection that meets a surface on the
// picture takes its light from, a camera image the engine keeps with its history.
Texture2D<float4> gi_picture_previous;

// x: the steps a reflection is traced through the depth in. y: how far, in world units. z: 1 where
// the frame before's picture is kept. w: unused.
uniform float4 reflection;

// The light arriving at each screen probe's surface blended with the probes around and the frame
// before's, its alpha below a half where the probe holds none, and each probe's surface's normal and
// distance from the eye, -1 for one on no surface, as gi_screen_filter.slang and gi_screen.slang
// left them, the camera's images where its screen probes are traced.
Texture2D<float4> gi_screen_blended;
Texture2D<float4> gi_screen_surfaces;

// The glow lights' light on the picture's surfaces at half its size, the share of the near light's
// rough light, the far lights' light and each texel's normal and what it says, as
// gi_screen_glow.slang left them.
Texture2D<float4> gi_glow_light;
Texture2D<float4> gi_glow_far;
Texture2D<float4> gi_glow_normal;

// x: a screen probe's tile's pixels along each side. y: 1 where the screen probes' light is read. z: 1
// where the glow lights' light is read from gi_glow_light, as it is where the screen probes are
// traced or stand for the glow lights alone. w: unused.
uniform float4 screen;

// The roughness from which a surface traces no reflection, the probes and the environment reflecting
// alone, its traced reflection fading out from half of it, since a probe's ways spread a reflection
// as widely as a surface of this roughness does (reflectedIn).
static const float GlossyRoughness = 0.5;

// The most directional lights whose share of the ground's light is added past the probes, Bevy's
// own most.
static const uint MostSuns = 10u;

// The points along a surface's normal a directional light's shadow map is first read at for its
// share of the ground's light past the probes, the first a cell of the field's coarsest cascade out
// and each twice as far as the one before, so the last lies thirty-two cells out, past the shadow a
// wall eleven cells high throws straight out from it under a sun twenty degrees up.
static const uint ReachSteps = 6u;

// Whether directional light i reaches the point t along n from p, through its shadow map.
bool sunAt(uint i, float3 p, float3 n, float t)
{
    float3 at = p + n * t;
    return passDirectionalShadow(i, at, float3(0.0, 1.0, 0.0), passViewDepth(at)) > 0.5;
}

// The share of directional light i's light on the ground past the probes a surface at p facing n
// takes, the share of the way along n out to farthest that lies past the first point the light
// reaches and short of the first surface along it, free, which is below zero where the field holds
// none. The ground a face sees at its shallow angles lies past the shadow the face's own mesh
// throws where the sun is low, and the further out the light begins, the less of that ground it
// lights. Read along the one line, the share changes across a face as sharply as the shadows and
// edges the line passes, where reading the whole ground the face sees would soften it.
float sunAlong(uint i, float3 p, float3 n, float cell, float farthest, float free)
{
    // With no field built there is no cell to step by, and the light is read at the surface itself.
    if (cell <= 0.0)
        return sunAt(i, p, n, 0.0) ? 1.0 : 0.0;
    float reach = free >= 0.0 ? min(free, farthest) : farthest;
    // Where the light reaches the point a cell out, the face takes the whole share, the ground
    // before it lit.
    if (sunAt(i, p, n, cell))
        return 1.0;
    float shaded = cell, lit = -1.0;
    for (float t = 2.0 * cell; t <= reach; t *= 2.0)
    {
        if (sunAt(i, p, n, t))
        {
            lit = t;
            break;
        }
        shaded = t;
    }
    if (lit < 0.0)
        return 0.0;
    // Four halvings narrow the first point lit to a sixteenth of the step it lies in, so the share
    // moves across a face in steps of a thirty-second at most, where the doubling alone leaves
    // bands.
    for (int halving = 0; halving < 4; halving++)
    {
        float middle = 0.5 * (shaded + lit);
        if (sunAt(i, p, n, middle))
            lit = middle;
        else
            shaded = middle;
    }
    return saturate((reach - 0.5 * (shaded + lit)) / farthest);
}

[shader("vertex")]
FullscreenOutput vertex(uint index : SV_VertexID)
{
    // At the near plane, which every surface's depth passes against, where Bevy's own triangle over
    // the view lies at the far plane and would be drawn over the sky alone.
    var corner = fullscreenTriangle(index);
    corner.position.z = 1.0;
    return corner;
}

// The light from all around a surface facing n that the probes leave to what lies past them, as a
// sky over a ground, the sky's light from above on the share of the sphere above the surface's
// horizon, (1 + n.y) / 2 of it, and below its horizon the light the ground sends back, the ground's
// color taken as the surface's own times the sky's light on it.
float3 distantAround(float3 sky, float3 n, float3 ground)
{
    float above = saturate(n.y * 0.5 + 0.5);
    return sky * (above + ground * (1.0 - above));
}

// The diffuse share of the light the environment maps gave a surface, as Bevy's
// environment_map_light works it out, the dielectric's and the metal's multiple scattering mixed by
// the metalness and the diffuse color times what the dielectric's single and multiple scattering
// leave, times the maps' irradiance (passEnvironmentAround).
float3 environmentGiven(PassSurface surface, float NdotV, float3 diffuse, float3 irradiance)
{
    float2 F_ab = passF_AB(surface.perceptual_roughness, NdotV);
    float Ems = 1.0 - (F_ab.x + F_ab.y);
    float3 F0[2] = { float3(0.16 * surface.reflectance * surface.reflectance), surface.base_color };
    float3 scattered[2];
    float3 left = float3(0.0);
    [unroll]
    for (int i = 0; i < 2; i++)
    {
        float3 FssEss = F0[i] * F_ab.x + F_ab.y;
        float3 Favg = F0[i] + (1.0 - F0[i]) / 21.0;
        scattered[i] = FssEss * Favg / (1.0 - Ems * Favg) * Ems;
        if (i == 0)
            left = 1.0 - (FssEss + scattered[i]);
    }
    return (lerp(scattered[0], scattered[1], surface.metallic) + diffuse * left) * irradiance;
}

// The light along r the eight probes of cascade c around p hold that a surface facing n sees, each
// weighed as bouncedIn weighs it with its sight of the surface blended between its texels
// (probeSeesBlended), times how much of the probes' weight those hold, and that share, whole at a
// twentieth of the weight. A probe's light along r is read from its eight by eight directions,
// blended between the four whose middles lie about r, so it spans the 25 degrees or so a texel
// does, as a surface of roughness 0.5 spreads its reflection, and from its faces r looks toward,
// which spread it as widely as a fully rough surface does, the two mixed by the roughness from 0.5
// to 1. The directions are sampled within each probe's block, its border holding the directions
// across each fold, at its slice's middle, so no probe lends its neighbor's light. A probe the
// surface does not see is left out, since along a mirror way it lends the light of that one way.
float4 reflectedIn(FieldInfo info, float3 p, float3 n, float3 r, float roughness, float count, float spacing, int c, float cascades)
{
    float4 oc = info.cascades[c].origin_and_cell;
    float3 q = clamp((p - oc.xyz) / (oc.w * spacing) - 0.5, 0.0, count - 1.0);
    int3 base = int3(floor(q));
    float3 f = q - float3(base);
    float3 r2 = r * r;
    float wide = saturate((roughness - 0.5) * 2.0);
    float2 along = octahedron(r) * float(WaysTexels - 2) + 1.0;
    float2 across = float2(count * float(WaysTexels));
    float deep = count * cascades;
    float3 sum = float3(0.0);
    float weights = 0.0, all = 0.0;
    for (int corner = 0; corner < 8; corner++)
    {
        int3 offset = int3(corner & 1, (corner >> 1) & 1, corner >> 2);
        int3 at = min(base + offset, int3(int(count) - 1));
        float3 lerps = lerp(1.0 - f, f, float3(offset));
        float3 faces = float3(0.0);
        float valid = 1.0;
        float3 moved = float3(0.0);
        for (int axis = 0; axis < 3; axis++)
        {
            int face = axis * 2 + (r[axis] < 0.0 ? 1 : 0);
            float4 texel = probe_cubes.Load(int4(face * int(count) + at.x, at.y, c * int(count) + at.z, 0));
            faces += texel.rgb * r2[axis];
            valid = min(valid, faceHolds(texel.a));
            moved[axis] = faceMove(texel.a);
        }
        float3 probe = oc.xyz + (float3(at) + 0.5 + moved) * (oc.w * spacing);
        float weight = lerps.x * lerps.y * lerps.z * valid * probeFacing(p, n, probe);
        float sees = probeSeesBlended(probe_reach, p, n, probe, at, c, count, oc.w * spacing);
        float3 uvw = float3((float2(at.xy * WaysTexels) + along) / across, (float(c * int(count) + at.z) + 0.5) / deep);
        sum += lerp(probe_ways.SampleLevel(probe_ways_sampler, uvw, 0.0).rgb, faces / Pi, wide) * weight * sees;
        weights += weight * sees;
        all += weight;
    }
    float share = saturate(weights / max(0.05 * all, 1e-5));
    return weights > 1e-5 ? float4(sum / weights * share, share) : float4(0.0);
}

// The light a rough surface at p facing n reflects along r from the probes it sees, times their
// share, and that share (reflectedIn), from the finest cascade of probes that holds p, fading to the
// next cascade's across its outer band as bouncedAt fades, or none where no cascade holds p.
float4 reflectedAlong(FieldInfo field, float3 p, float3 n, float3 r, float roughness, float count, float spacing, float cascades)
{
    FieldInfo info = probesOf(field, int(cascades));
    int c = fieldCascade(info, p, 1.0);
    if (c < 0 || c >= int(cascades))
        return float4(0.0);
    float own = c + 1 < int(cascades) && info.cascades[c + 1].origin_and_cell.w > 0.0 ? cascadeHold(info, c, p) : 1.0;
    float4 light = float4(0.0);
    [loop]
    for (int k = 0; k < 2; k++)
    {
        float share = k == 0 ? own : 1.0 - own;
        if (share > 0.0)
            light += reflectedIn(info, p, n, r, roughness, count, spacing, c + k, cascades) * share;
    }
    return light;
}

// Where q, a way from the eye, falls on the picture, its depth there and the depth the picture holds
// there, or false where it lies behind the eye or off the picture. Bevy's depth runs backwards,
// nearer greater.
bool onScreen(float3 q, out float2 uv, out float depth, out float held)
{
    uv = float2(0.0);
    depth = 0.0;
    held = 0.0;
    float4 clip = passClipAt(q);
    if (clip.w <= 1e-4)
        return false;
    float3 ndc = clip.xyz / clip.w;
    uv = float2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
    if (any(uv < 0.0) || any(uv > 1.0))
        return false;
    depth = ndc.z;
    held = passLoadDepth(min(int2(uv * float2(passPictureSize())), int2(passPictureSize()) - 1));
    return true;
}

// A ray from p along way traced through the picture's depth in steps that lengthen as they go,
// meeting a surface where it first passes behind the depth within two steps of it, or a quarter of
// a unit, the step halved five times to find where, the ray met only where the depth does not leap
// between the halving's ends and the surface there turns toward the ray. A ray that passed behind
// the depth so, or went off the picture, is left at the last point it stood in front of it in
// `left`, for the field to find what it passed behind. The ray's start, its hit and the points it
// passes are ways from the eye (passEyeOffset), so a distance from the eye is a point's length.
bool traceScreen(float3 p, float3 way, float length, int steps, out float3 hit, out float2 hitUv, out float left)
{
    hit = p;
    hitUv = float2(0.0);
    left = length;
    float before = 0.0;
    float behindFrom = -1.0;
    float3 eye = float3(0.0);
    for (int i = 0; i < steps; i++)
    {
        float s = float(i + 1) / float(steps);
        float t = length * s * s;
        float3 q = p + way * t;
        float2 uv;
        float depth, held;
        if (!onScreen(q, uv, depth, held))
        {
            left = behindFrom >= 0.0 ? behindFrom : before;
            return false;
        }
        if (held > 0.0 && depth < held)
        {
            float3 surface = passEyeOffset(uv, held);
            float behind = distance(eye, q) - distance(eye, surface);
            if (behind < max(length / float(steps) * 2.0, 0.25))
            {
                float near = before, far = t;
                float2 atUv = uv;
                float atHeld = held;
                [loop]
                for (int k = 0; k < 5; k++)
                {
                    float middle = (near + far) * 0.5;
                    float2 m;
                    float md, mh;
                    if (onScreen(p + way * middle, m, md, mh) && mh > 0.0 && md < mh)
                    {
                        far = middle;
                        atUv = m;
                        atHeld = mh;
                    }
                    else
                        near = middle;
                }
                hit = passEyeOffset(atUv, atHeld);
                // Across a thing's edge the depth leaps between the halving's ends, and a ray that
                // crossed it passed behind the thing.
                float2 frontUv;
                float frontDepth, frontHeld;
                bool leaps = false;
                if (onScreen(p + way * near, frontUv, frontDepth, frontHeld))
                {
                    float frontBy = frontHeld > 0.0 ? distance(eye, p + way * near) - distance(eye, passEyeOffset(frontUv, frontHeld)) : -1e6;
                    float behindBy = distance(eye, p + way * far) - distance(eye, hit);
                    leaps = behindBy - frontBy > max(0.25, 8.0 * (far - near));
                }
                // A face the ray meets from behind, its way leaving the surface, is not where it
                // meets the thing. A surface drawn forward, which the G-buffer does not hold, is
                // met, its facing unknown, where the cleared texel's normal had turned away every
                // ray meeting it along -z.
                int2 pixel = min(int2(atUv * float2(passPictureSize())), int2(passPictureSize()) - 1);
                uint4 met = gbuffer.Load(int3(passTexel(pixel), 0));
                float3 facing = passSurfaceOf(met).normal;
                if (!leaps && (!passHasSurface(met) || dot(facing, way) < 0.0))
                {
                    hitUv = atUv;
                    return true;
                }
            }
            if (behindFrom < 0.0)
                behindFrom = before;
        }
        before = t;
    }
    left = behindFrom >= 0.0 ? behindFrom : length;
    return false;
}

// The light a glossy surface at p facing n reflects along r, traced through the picture's depth and
// past it through the field, with in a how much of it is known, 1 where the ray met a surface, and
// 0 where it met nothing or the surface is too rough to trace for, where the probes and the
// environment reflect alone. A surface met on the picture reflects the light the frame before's
// picture showed where it was, faded to its shading by the field at the picture's edge, and one
// past the picture or hidden from it its color times the light reaching it, as the probes shade a
// hit (shadeHit). The surface's point is p in the world and o from the eye, which the trace through
// the depth goes from.
float4 tracedReflection(FieldInfo info, GiLights lights, float3 p, float3 o, float3 n, float3 r, float roughness)
{
    if (roughness >= GlossyRoughness)
        return float4(0.0);
    float cell = max(fieldCell(info, p), 0.02);
    float3 start = p + n * cell;
    float3 hit;
    float2 hitUv;
    float left;
    bool onPicture = traceScreen(o + n * cell, r, reflection.y, int(reflection.x), hit, hitUv, left);
    float3 hitFromEye = hit;
    if (onPicture)
        hit = passView.world_position + hit;
    else
    {
        float t = traceField(scene_field, scene_field_sampler, info, start, r, left, 1e5);
        if (t < 0.0)
            return float4(0.0);
        hit = start + r * t;
    }
    float3 shaded = shadeHit(scene_field, scene_field_sampler, info, scene_albedo, scene_faces, scene_glow, lights, glow_lights, probe_cubes,
        probe_cubes_at, probe_reach, hit, probes.x, probes.y, probes.z);
    if (!onPicture || reflection.z < 0.5)
        return float4(shaded, 1.0);
    float2 uv = passPreviousUvAt(hitFromEye);
    if (any(uv < 0.0) || any(uv > 1.0))
        return float4(shaded, 1.0);
    float edge = saturate(min(min(uv.x, 1.0 - uv.x), min(uv.y, 1.0 - uv.y)) * 12.0);
    float3 seen = gi_picture_previous.SampleLevel(scene_field_sampler, uv, 0.0).rgb;
    return float4(lerp(shaded, seen, edge), 1.0);
}

// The step toward a pixel's neighbor a pixel on or back along an axis, the one whose point lies
// nearer p, so a pixel at a thing's edge takes its neighbor on its own surface, which says how the
// surface's point moves from pixel to pixel. A pixel on the picture's edge has no neighbor past it,
// so it takes the one inside. Clamped to the picture, the neighbor past it would be the pixel
// itself, its step the pixel's point found twice, nothing but a float's rounding, and as the shorter
// of the two it would be taken, so the way the surface faces, made from it, and every weight that
// rests on that way would turn as the rounding falls. Each point is its way from the eye.
float3 nearerStep(int2 pixel, int2 step, float3 p)
{
    int2 size = int2(passPictureSize());
    int2 ahead = min(pixel + step, size - 1), behind = max(pixel - step, int2(0));
    float aheadDepth = any(ahead != pixel) ? passLoadDepth(ahead) : 0.0;
    float behindDepth = any(behind != pixel) ? passLoadDepth(behind) : 0.0;
    float3 forward = aheadDepth > 0.0 ? passEyeOffset(passUv(ahead), aheadDepth) - p : float3(1e10);
    float3 back = behindDepth > 0.0 ? p - passEyeOffset(passUv(behind), behindDepth) : float3(1e10);
    float3 nearer = dot(forward, forward) < dot(back, back) ? forward : back;
    return dot(nearer, nearer) < 1e18 ? nearer : float3(0.0);
}

// The four screen probes around a pixel, where each is, how much each counts for the light that
// bounces, 0 for one that holds no light or stands on no surface like the pixel's, and how much by
// how near it is alone, 0 for one on no surface.
struct ScreenProbes
{
    int2 at[4];
    float bounced[4];
    float near[4];
};

// Each probe weighed by how near it is, how alike its normal is to the surface's, and how near its
// distance from the eye is to the distance the surface's own plane lies at under the probe, found from
// how the surface's point moves from pixel to pixel, so a floor seen at a slant takes the probes up
// and down its slope as well as those beside it.
ScreenProbes screenProbesHere(float2 position, float3 toEye, float3 facing, float3 acrossOne, float3 downOne)
{
    ScreenProbes probes;
    [unroll]
    for (int none = 0; none < 4; none++)
    {
        probes.at[none] = int2(0);
        probes.bounced[none] = 0.0;
        probes.near[none] = 0.0;
    }
    if (screen.y < 0.5)
        return probes;
    uint across, down;
    gi_screen_blended.GetDimensions(across, down);
    float2 g = position / screen.x - 0.5;
    int2 base = int2(floor(g));
    float2 f = g - float2(base);
    float distance = length(toEye);
    [unroll]
    for (int corner = 0; corner < 4; corner++)
    {
        int2 offset = int2(corner & 1, corner >> 1);
        probes.at[corner] = clamp(base + offset, int2(0), int2(int(across) - 1, int(down) - 1));
        float4 surface = gi_screen_surfaces.Load(int3(probes.at[corner], 0));
        if (surface.w < 0.0)
            continue;
        float2 lerps = lerp(1.0 - f, f, float2(offset));
        probes.near[corner] = lerps.x * lerps.y;
        float2 toProbe = (float2(probes.at[corner]) + 0.5) * screen.x - position;
        float expected = length(toEye - acrossOne * toProbe.x - downOne * toProbe.y);
        float like = probes.near[corner] * pow(saturate(dot(facing, surface.xyz)), 8.0) * exp(-abs(surface.w - expected) / (0.02 * distance + 0.05));
        probes.bounced[corner] = gi_screen_blended.Load(int3(probes.at[corner], 0)).a < 0.5 ? 0.0 : like;
    }
    return probes;
}

// The indirect light reaching a pixel, irradiance over pi, blended between the four screen probes
// around it that stand on a surface like its own, or -1 where none does.
float3 screenBounced(ScreenProbes probes)
{
    float4 sum = float4(0.0);
    [unroll]
    for (int corner = 0; corner < 4; corner++)
        if (probes.bounced[corner] > 0.0)
            sum += float4(gi_screen_blended.Load(int3(probes.at[corner], 0)).rgb, 1.0) * probes.bounced[corner];
    return sum.w > 1e-3 ? sum.rgb / sum.w / Pi : float3(-1.0);
}

// The indirect light reaching a surface at p facing n, irradiance over pi, from those of the world's
// probes around it it sees with nothing the field holds between, faded to the next cascade across this
// one's outer band, or -1 where it sees none, which the caller reads from them all as bouncedAt reads
// them, since read here as well, bouncedAt's code would be in the pass twice. A pixel no screen probe
// on a surface like its own stands near, as where two walls meet, reads it, since a probe beyond a
// wall thinner than the probes' spacing is seen by bouncedAt's reach where the point it judges from
// lies in the other wall's cells, and would lend a thin room's corner the light of a lamp outside.
float3 bouncedSeen(FieldInfo field, float3 p, float3 n)
{
    int cascades = int(probes.z);
    FieldInfo info = probesOf(field, cascades);
    int c = fieldCascade(info, p, 1.0);
    if (c < 0 || c >= cascades)
        return float3(0.0);
    float own = c + 1 < cascades && info.cascades[c + 1].origin_and_cell.w > 0.0 ? cascadeHold(info, c, p) : 1.0;
    float3 light = float3(0.0);
    [loop]
    for (int k = 0; k < 2; k++)
    {
        float share = k == 0 ? own : 1.0 - own;
        if (share <= 0.0)
            continue;
        float4 seen = bouncedSeenSum(scene_field, scene_field_sampler, field, info, probe_cubes, probe_cubes_at, p, n, probes.x, probes.y, c + k);
        if (seen.w <= 1e-5)
            return float3(-1.0);
        light += seen.rgb / seen.w * share;
    }
    return light / Pi;
}

// The light the glow lights send a pixel straight, irradiance over pi, as gi_screen_glow.slang left it
// on the two by two texels of its half-sized images around the pixel, the share each texel takes of
// the rough light of the glow light that gives it the most of it near it (glowLightRough,
// glowLightNear), worked out here at the pixel with the pixel's own normal, and the other lights'
// light as it is. Each texel weighed by how near it is, how alike its normal is to the surface's, and
// how near its point's distance from the eye is to the distance the surface's own plane lies at
// there, as the screen probes are weighed. A pixel whose like texels no probe around holds marches to
// the lights' middles itself, which this asks for with -1, the march's code in the pass once, and one
// no texel around holds a point like its own, as along a thin mesh, takes the texels around on any
// surface by how near each is, since a march from those few pixels holds back each group of pixels
// the GPU runs together, every group waiting on its slowest.
float3 glowLightsHere(FieldInfo info, float2 position, float3 p, float3 n, float3 toEye, float3 facing, float3 acrossOne, float3 downOne)
{
    int count = min(int(gi_lights[0].counts.w), MostGlowLights);
    if (count == 0)
        return float3(0.0);
    uint width, height;
    gi_glow_light.GetDimensions(width, height);
    float2 g = position * 0.5 - 0.5;
    int2 base = int2(floor(g));
    float2 f = g - float2(base);
    float distance = length(toEye);
    float margin = max(fieldCell(info, p), 0.0) * 0.5;
    float3 alike = float3(0.0), anywhere = float3(0.0);
    float alikeWeight = 0.0, anywhereWeight = 0.0, askWeight = 0.0;
    bool onLight = false;
    // The rough light of the last light a texel named, so texels that name the same light work it out
    // once.
    int named = -1;
    float3 rough = float3(0.0);
    [unroll]
    for (int corner = 0; corner < 4; corner++)
    {
        int2 offset = int2(corner & 1, corner >> 1);
        int3 texel = int3(clamp(base + offset, int2(0), int2(int(width) - 1, int(height) - 1)), 0);
        float4 held = gi_glow_light.Load(texel);
        float4 normal = gi_glow_normal.Load(texel);
        int kind = int(normal.w * 255.0 + 0.5);
        if (kind == 0)
            continue;
        float2 lerps = lerp(1.0 - f, f, float2(offset));
        float near = lerps.x * lerps.y;
        float2 toTexel = (float2(base + offset) + 0.5) * 2.0 - position;
        float expected = length(toEye - acrossOne * toTexel.x - downOne * toTexel.y);
        float weight = near * pow(saturate(dot(facing, normal.xyz * 2.0 - 1.0)), 8.0) * exp(-abs(held.a - expected) / (0.02 * distance + 0.05));
        onLight = onLight || kind == GlowOnLight;
        if (kind == GlowAsk)
            askWeight += weight;
        if (kind >= GlowOnLight)
            continue;
        int dominant = kind - 2;
        if (dominant >= 0 && dominant != named)
        {
            GlowLight light = glow_lights[min(dominant, count - 1)];
            float faded = glowLightFade(light, p, n);
            rough = faded > 0.0 ? glowLightRough(light, p, n, margin) * (faded * glowLightNear(light, p)) : float3(0.0);
            named = dominant;
        }
        float3 lit = (dominant >= 0 ? held.rgb * rough : float3(0.0)) + gi_glow_far.Load(texel).rgb;
        alike += lit * weight;
        alikeWeight += weight;
        anywhere += lit * near;
        anywhereWeight += near;
    }
    // A pixel whose texels around lie on a glow light's own surface alone takes no other's.
    if (alikeWeight > 1e-3)
        return alike / (alikeWeight * Pi);
    if (anywhereWeight > 1e-3 && askWeight <= 1e-3)
        return anywhere / (anywhereWeight * Pi);
    if (onLight && askWeight <= 1e-3)
        return float3(0.0);
    // A pixel on a lamp's own side, whose half-sized texels lie across its edge, takes no other light's
    // either, where marching would cost the pass a march at every pixel along the sides of a room's
    // lamps.
    [loop]
    for (int i = 0; i < count; i++)
        if (glowLightNear(glow_lights[i], p) > 0.0 && glowLightOn(glow_lights[i], p, n, margin))
            return float3(0.0);
    return float3(-1.0);
}

[shader("fragment")]
float4 fragment(FullscreenOutput input) : SV_Target
{
    // The sun and each directional light through the camera's air, as Bevy's lighting gives them
    // the picture, where the lights give the sun as it is above the air, read before any pixel is
    // discarded, since a read of the air once a group's threads have parted faults on Mesa's
    // llvmpipe (clouds.slang's brightest).
    GiLights lights = gi_lights[0];
    if (lights.sunDirection.w > 0.5)
        lights.sunColor.rgb *= passAtmosphereTransmittance(passView.world_position, lights.sunDirection.xyz);
    float3 through[MostSuns];
    for (uint i = 0u; i < min(passLights.n_directional_lights, MostSuns); i++)
        through[i] = passAtmosphereTransmittance(passView.world_position, passLights.directional_lights[i].direction_to_light);
    // Bevy's share of the camera's map (passViewMapAsBevy), read before the discard with the
    // transmittance, since a read past the discard runs in the threads still running alone and a
    // uniform read there is not the same for every thread.
    float mapAsBevy = passViewMapAsBevy();

    FieldInfo info = scene_field_info[0];
    int2 pixel = passPixelAt(input.position);
    float depth = passLoadDepth(pixel);
    uint4 gpixel = gbuffer.Load(int3(passTexel(pixel), 0));
    if (depth <= 0.0 || !fieldOn(info) || !passHasSurface(gpixel))
        discard;

    PassSurface surface = passSurfaceOf(gpixel);
    if (surface.unlit)
        discard;

    float3 fromEye = passEyeOffset(input.uv, depth);
    float3 world = passView.world_position + fromEye;
    float3 n = surface.normal;
    float3 V = normalize(-fromEye);
    float NdotV = max(dot(n, V), 0.0001);
    float3 diffuse = surface.base_color * (1.0 - surface.metallic);

    // Bevy's screen-space ambient occlusion where the camera has it, read where Bevy's lighting
    // reads it, at the window's pixel held to the texture's size, so the stand-in's single texel
    // answers for every pixel of a camera without it, and the occlusion Bevy's lighting gave the
    // surface's light from all around under it, the diffuse light's and the reflection's.
    uint occlusionWidth, occlusionHeight;
    ambient_occlusion.GetDimensions(occlusionWidth, occlusionHeight);
    float visibility = ambient_occlusion.Load(int3(min(passTexel(pixel), int2(occlusionWidth, occlusionHeight) - 1), 0)).r;
    float specularOcclusion;
    float3 occlusion = passAmbientOcclusion(visibility, surface.diffuse_occlusion, surface.base_color, surface.perceptual_roughness, NdotV, specularOcclusion);

    // How the surface's point moves from pixel to pixel, and the way it faces as the depth gives it,
    // which weigh the screen probes and the glow lights' texels around the pixel.
    float3 toEye = -fromEye;
    float3 acrossOne = nearerStep(pixel, int2(1, 0), fromEye), downOne = nearerStep(pixel, int2(0, 1), fromEye);
    float3 facing = surfaceNormal(cross(acrossOne, downOne), toEye);
    if (dot(facing, toEye) < 0.0)
        facing = -facing;

    // How much of the light from all around the probes give, all of it inside the last cascade and
    // none past its outer band, and the light they hold here, irradiance over pi, the screen's probes'
    // within the world's second cascade, fading to the world's across its outer band, since switched
    // there, a floor across the band would show a step. A pixel the screen's probes stand around on
    // no surface like its own, as at a corner, reads the world's probes it sees through the field.
    float held = bouncedHold(info, world, n, probes.y, probes.z);
    float3 bounced = float3(0.0);
    if (held > 0.0)
    {
        ScreenProbes around = screenProbesHere(input.position.xy - passView.viewport.xy, toEye, facing, acrossOne, downOne);
        float3 near = screenBounced(around);
        float screened = near.x >= 0.0 ? probesHold(probesOf(info, int(probes.z)), world, n, probes.y, min(1, int(probes.z) - 1)) : 0.0;
        bounced = screened > 0.0 ? near : float3(0.0);
        if (screened < 1.0)
        {
            bool edge = screen.y > 0.5 && near.x < 0.0 && around.near[0] + around.near[1] + around.near[2] + around.near[3] > 0.0;
            float3 far = edge ? bouncedSeen(info, world, n) : float3(-1.0);
            if (far.x < 0.0)
                far = bouncedAt(probe_cubes, probe_cubes_at, probe_reach, info, world, n, probes.x, probes.y, probes.z) / Pi;
            bounced = lerp(far, bounced, screened);
        }
    }

    // Past the probes, the sky over a ground and each directional light's share of the ground's
    // light, read through its shadow map along the surface's normal (sunAlong) short of the first
    // surface the field holds along the way, which keeps a wall across a narrow alley from lending
    // the face the ground past it. A face turned from the sun lies behind its own mesh as the sun
    // sees it, and the points near it along its normal lie in its own shadow where the sun is low,
    // though past that shadow lies the lit ground the face sees at its shallow angles, as a yard's
    // wall in shade sees its sunlit floor.
    float3 distant = float3(0.0);
    if (held < 1.0)
    {
        // The environment map's light from above with the ambient light, the sky over a ground reading
        // the environment's irradiance facing up.
        distant = distantAround(lights.sky.rgb + passEnvironmentDiffuse(float3(0.0, 1.0, 0.0)) * passView.exposure, n, diffuse);
        float below = saturate(0.5 - n.y * 0.5);
        if (below > 0.0)
        {
            int c = fieldCoarsestBuilt(info, int(info.counts.x) - 1);
            float cell = c < 0 ? 0.0 : info.cascades[c].origin_and_cell.w;
            float farthest = cell * float(1u << (ReachSteps - 1u));
            float free = traceField(scene_field, scene_field_sampler, info, world, n, cell, farthest);
            for (uint i = 0u; i < min(passLights.n_directional_lights, MostSuns); i++)
            {
                DirectionalLight light = passLights.directional_lights[i];
                float floor = saturate(light.direction_to_light.y);
                if (floor <= 0.0)
                    continue;
                float reached = sunAlong(i, world, n, cell, farthest, free);
                distant += diffuse * light.color.rgb * through[i] / Pi * passView.exposure * floor * reached * below;
            }
        }
    }

    float3 added = diffuse * (bounced * held + distant * (1.0 - held)) * occlusion;

    // The glow lights' light straight to the surface, the four brightest within reach shadowed by a
    // march through the field to the middle of each, the probes' rays leaving a carried emitter's
    // light to them. A march to the halves of each face a light shows reads as the march to its middle
    // does and costs a march for each half at every pixel, so a pixel where no screen probe stands
    // near marches to the middle alone.
    // Where the screen's probes are traced, or stand for the glow lights alone, a pixel reads their
    // texels instead, at a cost the lights do not change (glowLightsHere).
    if (lights.counts.w > 0.5)
    {
        float3 glowing = screen.z > 0.5 ? glowLightsHere(info, input.position.xy - passView.viewport.xy, world, n, toEye, facing, acrossOne, downOne) : float3(-1.0);
        if (glowing.x < 0.0)
            glowing = glowLightsAt(scene_field, scene_field_sampler, info, glow_lights, uint(lights.counts.w), world, n, 4, false, float3(0.0)) / Pi;
        added += diffuse * glowing;
    }

    // The diffuse share of the light from all around Bevy's lighting still gives the surface, taken
    // back, in the order bevy_pbr 0.20's pbr_functions takes it with the bridge's mend, the
    // irradiance volumes' light where one holds the surface and the environment maps' elsewhere,
    // the reflection probes' blended with the camera's map at the intensity Bevy's uniform holds
    // for it, then its ambient term's at the color its lights hold, which it adds after either.
    float viewShare;
    bool inVolume;
    float3 around = passEnvironmentAround(world, n, viewShare);
    float3 volumes = passIrradianceVolumesAround(world, n, inVolume);
    float3 aroundGiven = inVolume ? volumes * diffuse : environmentGiven(surface, NdotV, diffuse, around);
    float2 F_ab = passF_AB(1.0, NdotV);
    float3 given = ((diffuse * F_ab.x + F_ab.y) * passLights.ambient_color.rgb + aroundGiven) * occlusion * passView.exposure;

    // The light from all around a glossy surface reflects, the camera's environment map along the
    // mirror way bent toward the normal as Bevy reads it (passRadianceWay) and the ambient light's
    // gloss as Bevy's ambient term works it out, given from the pass's own copy of each
    // (skySpecular), with what Bevy still draws of them taken back (bevySpecular). The reflection
    // traced through the picture and the field as far as it met a surface takes its place, fading
    // out as the surface grows rough. In the rest, where the probes hold the surface, it is the
    // light the probes it sees hold along the mirror way, read from each one's eight by eight
    // directions and toward its faces as the surface grows rough past a half (reflectedAlong), the
    // light reaching the surface standing in for the probes it does not see, times the share Bevy's
    // table gives the surface's gloss, and the sky's past the probes. The sky's times the share of
    // the sky the probes saw along the mirror way would give a closed room's walls no reflection at
    // all, where read along the mirror way from the probes they reflect the room around them, and
    // the probes' rays carry the gloss of what they meet (shadeProbeHit) for the reflections' own.
    // The directions are read rather than a cosine lobe about the mirror way from the probes'
    // faces, which would take a sunlit floor's reflection in the light of the walls and blocks
    // around it. The camera's map's reflection and the traced one are taken in the share of the
    // blend the reflection probes leave, all of it where none holds the surface, since a reflection
    // probe's share is the room as its capture saw it and is left as Bevy gave it.
    float3 r = reflect(-V, n);
    float roughness = surface.perceptual_roughness;
    float3 f0 = lerp(float3(0.16 * surface.reflectance * surface.reflectance), surface.base_color, surface.metallic);
    float2 F_ab_r = passF_AB(roughness, NdotV);
    float3 specularShare = f0 * F_ab_r.x + F_ab_r.y;
    float3 environment = passHasEnvironment() ? viewShare * specularShare * passEnvironmentSpecular(passRadianceWay(n, r, roughness), roughness) * specularOcclusion : float3(0.0);
    float3 ambientShare = specularShare * saturate(dot(f0, float3(50.0 * 0.33))) * occlusion;
    float3 skySpecular = environment * passView.exposure + ambientShare * lights.sky.rgb / AmbientReturned;
    float3 bevySpecular = (environment * mapAsBevy + ambientShare * passLights.ambient_color.rgb) * passView.exposure;
    float4 traced = tracedReflection(info, lights, world, fromEye, n, r, roughness);
    float gloss = traced.a * (1.0 - smoothstep(GlossyRoughness * 0.5, GlossyRoughness, roughness));
    float4 along = held > 0.0 ? reflectedAlong(info, world, n, r, roughness, probes.x, probes.y, probes.z) : float4(0.0);
    float3 lobe = along.rgb + bounced * (1.0 - along.a);
    float3 reflected = occlusion * specularOcclusion;
    float3 fromAround = lerp(skySpecular, viewShare * reflected * specularShare * lobe, held);
    float3 specular = fromAround * (1.0 - gloss) + viewShare * reflected * traced.rgb * gloss * specularShare;

    return float4(added - given + specular - bevySpecular, 0.0);
}
