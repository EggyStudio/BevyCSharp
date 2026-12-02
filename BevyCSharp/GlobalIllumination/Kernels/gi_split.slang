// The passes of the split radiance cascades over the bridge's field and the camera's view, the hand
// the RadianceCascades module declares in rc_split.slang given over what the bridge holds, and an
// entry for each of the module's passes, a dispatch each in the order the module runs them. The
// split cascades keep probes only near the surfaces the eye sees, in a store keyed by cascade and
// cell, and trace each seen point's rays split by how far along them their parts lie among the
// cascades' intervals, as rc_split.slang and the module's README tell.
//
// The seen points are the camera's pixels, a pixel's place read from the prepass depth and its
// normal from the G-buffer, as the light pass reads the surface it lights (gi_light.slang), so the
// points the store gathers for are those the picture shades. A pixel the G-buffer holds no surface
// for, as a leaf drawn forward, takes the field's normal at its place. A part of a ray is marched
// through the scene's distance field as the world probes' rays are, and a surface it meets sends
// back its own light from the sun, the lamps and its glow, as the probes' trace shades it
// (shadeProbeHit), and the irradiance the store's probes about it hold times its albedo over pi in
// place of the world probes' cubes, so the store carries the light's bounces from frame to frame.
// The store's memory is five buffers, its uints and the two halves of its sums as 32-bit atomics,
// since WGSL changes a uint atomically only in an array of atomics, and its light as float4 in two
// halves, the probes' own light and the light merged from above.
import bcs_pass;
import bcs_field;
import bcs_gi;
import bcs_glow;
import rc_split;

Texture3D<float4> field;
SamplerState field_sampler;
StructuredBuffer<FieldInfo> info;
Texture3D<float4> albedo;
Texture3D<uint> faces;
// The light each cell's surfaces emit, as field_resolve.slang writes it beside the colors.
Texture3D<float4> glow;
StructuredBuffer<GiLights> lights;
// The share of the sun's light the camera's air lets through toward it, as gi_sky.slang wrote it
// on the camera the frame before, by which the world probes' trace dims the sun too.
StructuredBuffer<float4> air;
StructuredBuffer<GlowLight> glow_lights;
// The camera's environment map's light along each way folded onto an octahedron, the frame
// before's, alpha 1 where the camera has one (gi_sky.slang).
Texture2D<float4> sky_map;
Texture2D<uint4> gbuffer;

// The store, laid out by the module (splitUints, splitSums and splitLights give each one's size),
// each buffer bound whole, since a storage binding holds 2^27 bytes at most on the least device.
// The light is kept in two halves, the probes' own light (splitLightFirst over every cascade) and
// the light merged from above past it, as the module lays them out, since the whole of it at the
// store's usual shape is near twice what one binding holds and each half fits.
RWStructuredBuffer<Atomic<uint>> split_uints;
RWStructuredBuffer<Atomic<uint>> split_light_sums;
RWStructuredBuffer<Atomic<uint>> split_ray_sums;
RWStructuredBuffer<float4> split_light_own;
RWStructuredBuffer<float4> split_light_merged;

// The light each pixel takes of the store (gatherSurface), which a diffuse surface reflects its
// albedo over pi of, a view image of the camera's, alpha 1 where the store holds the pixel's place
// and 0 where it does not or the pixel sees no surface.
RWTexture2D<float4> gi_split_taken;

// x: the most probes of the finest cascade the store holds, a power of two. y: the count of
// cascades. z: the cascade a pass of one cascade's probes runs over, askCascadeProbes' and
// mergeSplitCascade's. w: unused.
uniform uint4 split;
// x: the finest cascade's spacing. y: the spreads past which a way's frames disagree with what it
// keeps (keepSplitLight), 0 for a way that keeps its history always.
uniform float4 split_numbers;

// The frame as the module reads it, the eye the field's cascades lie about, about which the
// store's keys are read back as cells, and the frame's count from the start, which the ways of a
// seen point's rays turn by.
SplitFrame splitFrame()
{
    SplitFrame frame;
    frame.eye = info[0].eye.xyz;
    frame.frame = uint(lights[0].counts.y);
    return frame;
}

SplitStore splitShape()
{
    SplitStore shape;
    shape.slots = split.x;
    shape.spacing = split_numbers.x;
    shape.cascades = split.y;
    return shape;
}

// The lights as the world probes' trace reads them, the sun dimmed through the camera's air.
GiLights splitLights()
{
    GiLights lit = lights[0];
    lit.sunColor.rgb *= air[0].rgb;
    return lit;
}

struct SplitUints : IStoreUints
{
    uint load(uint index) { return split_uints[index].load(); }
    void store(uint index, uint value) { split_uints[index].store(value); }
    uint add(uint index, uint value) { return split_uints[index].add(value); }
    uint compareExchange(uint index, uint expected, uint desired) { return split_uints[index].compareExchange(expected, desired); }
}

struct SplitSums : IStoreSums
{
    uint loadLight(uint index) { return split_light_sums[index].load(); }
    void storeLight(uint index, uint value) { split_light_sums[index].store(value); }
    void addLight(uint index, uint value) { split_light_sums[index].add(value); }
    uint loadRays(uint index) { return split_ray_sums[index].load(); }
    void storeRays(uint index, uint value) { split_ray_sums[index].store(value); }
    void addRays(uint index, uint value) { split_ray_sums[index].add(value); }
}

// The store's light over its two halves, an index past the probes' own light reading the merged.
struct SplitLight : IStoreLight
{
    // The float4 of the probes' own light, splitLightFirst over every cascade.
    uint first;

    float4 lightAt(uint index) { return index < first ? split_light_own[index] : split_light_merged[index - first]; }

    void keepLight(uint index, float4 light)
    {
        if (index < first)
            split_light_own[index] = light;
        else
            split_light_merged[index - first] = light;
    }
}

SplitLight splitLight()
{
    SplitLight kept;
    kept.first = splitLightFirst(splitShape(), split.y);
    return kept;
}

// The sky a ray that leaves the field takes, the ambient light's and the camera's environment
// map's where it has one, as the world probes' rays take it.
struct SplitSky : ISky
{
    float3 skyAlong(float3 way)
    {
        float4 environment = sky_map.SampleLevel(field_sampler, octahedron(way), 0.0);
        return lights[0].sky.rgb + (environment.a > 0.5 ? environment.rgb : float3(0.0));
    }
}

// The camera's pixels as the module's seen points, a thread a pixel, the index running along each
// row of the picture.
struct SeenPixels : IVisiblePoints
{
    int2 pixelOf(uint index)
    {
        uint across = passPictureSize().x;
        return int2(int(index % across), int(index / across));
    }

    float3 placeAt(uint index)
    {
        int2 pixel = pixelOf(index);
        return passView.world_position + passEyeOffset(passUv(pixel), passLoadDepth(pixel));
    }

    float3 normalAt(uint index)
    {
        uint4 texel = gbuffer.Load(int3(passTexel(pixelOf(index)), 0));
        if (passHasSurface(texel))
            return passSurfaceOf(texel).normal;
        return fieldNormal(field, field_sampler, info[0], placeAt(index));
    }

    void keepTaken(uint index, float3 taken)
    {
        gi_split_taken[pixelOf(index)] = float4(taken, 1.0);
    }

    // A pixel sees a surface where its depth is nearer than the far plane's, the field is on and
    // the surface is lit, since an unlit surface takes no light the store would gather for it.
    bool seenAt(uint index)
    {
        uint2 size = passPictureSize();
        if (index >= size.x * size.y || !fieldOn(info[0]))
            return false;
        int2 pixel = pixelOf(index);
        if (passLoadDepth(pixel) <= 0.0)
            return false;
        uint4 texel = gbuffer.Load(int3(passTexel(pixel), 0));
        return !passHasSurface(texel) || !passSurfaceOf(texel).unlit;
    }
}

// The light a surface the field holds at p sends back along a ray that met it, its own light as
// the world probes' trace shades it (shadeProbeHit), the sun's and the lamps' times its diffuse and
// glossy shares, the lamps that cast shadows hidden where the field stands between, the brightest
// glow lights' and the light it emits, and its diffuse share over pi times the irradiance the
// store's probes about it hold (splitHitLight), by the share of the light of the frame before the
// world probes' bounce takes (GiLights.counts.z). A hit of a seen point's ray asks the store for a
// seed where no probe about it stands (askHitProbe), and a seed's own rays ask for none, so the
// seeds stand one step off the seen faces.
float3 fieldHitLight(float3 p, float3 way, bool asks)
{
    FieldInfo fieldInfo = info[0];
    GiLights lit = splitLights();
    float3 n = fieldNormal(field, field_sampler, fieldInfo, p);
    float3 gloss;
    float3 paint = surfaceFacing(faces, albedo, field_sampler, fieldInfo, p, n, gloss);
    float2 ab = splitSum(gloss.x, saturate(dot(n, -way)));
    float3 f0 = lerp(float3(0.16 * gloss.z * gloss.z), paint, gloss.y);
    float3 glossy = f0 * ab.x + ab.y;
    float3 diffuse = paint * (1.0 - gloss.y) * saturate(1.0 - glossy);
    float3 own = (diffuse + glossy) * (directLight(field, field_sampler, fieldInfo, lit, p, n)
            - hiddenLampLight(field, field_sampler, fieldInfo, lit, p, n)
            + glowLightsAt(field, field_sampler, fieldInfo, glow_lights, uint(lit.counts.w), p, n, 2, false, way) / Pi)
        + surfaceGlowUncarried(glow, albedo, field_sampler, fieldInfo, p);
    SplitUints uints;
    SplitFrame frame = splitFrame();
    SplitStore shape = splitShape();
    if (asks)
        askHitProbe(uints, frame, shape, p, n);
    return own + diffuse / Pi * splitHitLight(uints, splitLight(), frame, shape, p, n) * lit.counts.z;
}

// A part of a ray marched through the field as the world probes' rays are (traceField), which
// tells how the part ended where traceField's -1 does not, the module taking the sky's light for a
// ray that left the field and the cascade above's for one that passed its end.
struct FieldRays : IRayHits
{
    // Whether a surface the ray meets is shaded, as in the passes that trace rays and add their
    // light to the probes. The passes that read where a ray ends alone, the asks for the seen
    // points' probes, the merge's marches across the gap to the probes above and the gather's
    // toward the probes about a point, leave it unset and shade none.
    bool lit;
    // Whether a surface the ray meets asks the store for a seed, as a seen point's ray's does.
    bool asks;

    ProbeRay along(float3 origin, float3 way, float start, float end)
    {
        FieldInfo fieldInfo = info[0];
        ProbeRay ray;
        ray.carried = 1.0;
        ray.light = float3(0.0);
        ray.ended = RayCapped;
        // The field reads the face a ray leaves within a band of its cells about it, which the
        // module's start off the face does not know, so a march begun there would meet that face
        // at once. It begins half a cell of the field along the way at least, short of a wall
        // standing within a cell of where the ray begins, which a march begun a whole cell along
        // could step past.
        int first = fieldCascade(fieldInfo, origin, 1.0);
        float t = first < 0 ? start : max(start, 0.5 * fieldInfo.cascades[first].origin_and_cell.w);
        for (int i = 0; i < 64; i++)
        {
            if (t >= end)
            {
                ray.ended = RayPast;
                t = end;
                break;
            }
            float3 p = origin + way * t;
            int c = fieldCascade(fieldInfo, p, 1.0);
            if (c < 0)
            {
                ray.ended = RayLeft;
                break;
            }
            float cell = fieldInfo.cascades[c].origin_and_cell.w;
            float d = fieldDistanceIn(field, field_sampler, fieldInfo, c, p);
            if (d < cell * 0.1)
            {
                ray.ended = RayMet;
                if (lit)
                    ray.light = fieldHitLight(p, way, asks);
                break;
            }
            t += max(d, cell * 0.25);
        }
        ray.t = t;
        return ray;
    }
}

FieldRays fieldRays(bool lit, bool asks)
{
    FieldRays rays;
    rays.lit = lit;
    rays.asks = asks;
    return rays;
}

// The index of the seen point a thread of a pass over the picture's pixels stands for, past every
// point where the thread lies outside the picture, which seenAt reads as no surface.
uint seenIndex(uint2 id)
{
    uint2 size = passPictureSize();
    return id.x < size.x && id.y < size.y ? id.y * size.x + id.x : 0xFFFFFFFFu;
}

// The index a thread of a pass over the store stands for, its dispatch laid in rows of 1024 groups
// of 64, since the ways of every cascade at the store's usual shape number more than a dispatch's
// 65535 groups of 64 along one side. A thread past the last index the pass runs over is let go by
// the module's pass itself.
uint storeIndex(uint3 id)
{
    return id.y * 65536u + id.x;
}

// Empties the table and its asks for seeds and counts the probes by age, a thread a slot of the
// table (splitTableSlots).
[shader("compute")]
[numthreads(64, 1, 1)]
void clear_table(uint3 id : SV_DispatchThreadID)
{
    SplitUints uints;
    clearSplitTable(uints, splitFrame(), splitShape(), storeIndex(id));
}

// Puts back in the table each probe asked for within its pool's room and frees the rest, a thread
// an entry of every pool (splitEntries).
[shader("compute")]
[numthreads(64, 1, 1)]
void keep_probes(uint3 id : SV_DispatchThreadID)
{
    SplitUints uints;
    keepSplitProbes(uints, splitFrame(), splitShape(), storeIndex(id));
}

// Asks for the probe of the finest cascade each seen point adds its rays to, a thread a pixel.
[shader("compute")]
[numthreads(8, 8, 1)]
void ask_seen(uint3 id : SV_DispatchThreadID)
{
    SeenPixels points;
    SplitUints uints;
    askSeenProbes(points, fieldRays(false, false), uints, splitFrame(), splitShape(), seenIndex(id.xy));
}

// Asks for the probe above each probe of the cascade split.z asked for, a thread an entry of its
// pool (splitPoolProbes), once for each cascade but the coarsest, the finest first.
[shader("compute")]
[numthreads(64, 1, 1)]
void ask_cascade(uint3 id : SV_DispatchThreadID)
{
    SplitUints uints;
    askCascadeProbes(uints, splitFrame(), splitShape(), split.z, storeIndex(id));
}

// Sends each seen point's rays and adds their parts to the probes of each cascade, a thread a
// pixel, each hit asking for a seed where no probe about it stands.
[shader("compute")]
[numthreads(8, 8, 1)]
void trace_seen(uint3 id : SV_DispatchThreadID)
{
    SeenPixels points;
    SplitSky sky;
    SplitUints uints;
    SplitSums sums;
    traceSeenRays(points, fieldRays(true, true), sky, uints, sums, splitFrame(), splitShape(), seenIndex(id.xy));
}

// Counts the seeds the hits asked for by their level and order, a thread a slot of the table.
[shader("compute")]
[numthreads(64, 1, 1)]
void count_seeds(uint3 id : SV_DispatchThreadID)
{
    SplitUints uints;
    countSeedAsks(uints, splitFrame(), splitShape(), storeIndex(id));
}

// Takes an entry of the finest pool for each seed its room leaves, a thread a slot of the table.
[shader("compute")]
[numthreads(64, 1, 1)]
void take_seeds(uint3 id : SV_DispatchThreadID)
{
    SplitUints uints;
    takeSeedAsks(uints, splitFrame(), splitShape(), storeIndex(id));
}

// Sends the rays of each probe of the finest cascade that holds a seed, a thread a light of the
// finest pool (splitLightFirst of cascade 1), their hits asking for no seed of their own.
[shader("compute")]
[numthreads(64, 1, 1)]
void trace_seeds(uint3 id : SV_DispatchThreadID)
{
    SplitSky sky;
    SplitUints uints;
    SplitSums sums;
    traceSeedRays(fieldRays(true, false), sky, uints, sums, splitFrame(), splitShape(), storeIndex(id));
}

// Keeps each way's light from the frame's sums and empties them, a thread a way of every cascade
// (splitLightFirst of the count of cascades).
[shader("compute")]
[numthreads(64, 1, 1)]
void keep_light(uint3 id : SV_DispatchThreadID)
{
    SplitUints uints;
    SplitSums sums;
    keepSplitLight(uints, sums, splitLight(), splitFrame(), splitShape(), storeIndex(id), split_numbers.y);
}

// Merges the ways of the cascade split.z with those of the cascade above, a thread a way of its
// pool (splitPoolProbes times splitWays), once for each cascade, the coarsest first.
[shader("compute")]
[numthreads(64, 1, 1)]
void merge_cascade(uint3 id : SV_DispatchThreadID)
{
    SplitSky sky;
    SplitUints uints;
    mergeSplitCascade(fieldRays(false, false), uints, splitLight(), sky, splitFrame(), splitShape(), split.z, storeIndex(id));
}

// Gathers each seen point's light from the finest probes about it into gi_split_taken, a thread a
// pixel. A pixel that sees no surface, or whose place the store does not hold (splitHolds), takes
// none with alpha 0, so a reader tells it from a place the store holds and has lit none.
[shader("compute")]
[numthreads(8, 8, 1)]
void gather_seen(uint3 id : SV_DispatchThreadID)
{
    SeenPixels points;
    SplitUints uints;
    uint index = seenIndex(id.xy);
    if (index == 0xFFFFFFFFu)
        return;
    if (!points.seenAt(index) || !splitHolds(splitFrame(), splitShape(), points.placeAt(index)))
    {
        gi_split_taken[int2(id.xy)] = float4(0.0);
        return;
    }
    gatherSurface(fieldRays(false, false), uints, splitLight(), splitFrame(), splitShape(), points, index);
}
