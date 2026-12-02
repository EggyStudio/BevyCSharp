# Ray tracing

Bevy's ray-traced lighting, and rays a game traces through its scene itself.

### Ray-traced lighting

On a GPU with ray tracing hardware, Bevy's Solari lights the scene by tracing rays instead:

<!-- compiled with:
Config config = new();
Entity camera = default, floor = default, wall = default;
AssetHandle floorMesh = default, wallMesh = default;
-->
```csharp
config.RayTracedLighting = true;                  // when the app is made

Render.SetRayTracedLighting(camera, true);
Render.SetRayTraced(floor, floorMesh);            // every mesh the rays should meet
Render.SetRayTraced(wall, wallMesh);
```

Direct light comes from every light and every emissive surface, found by rays rather than shadow
maps, so an emissive screen lights the face in front of it, and indirect light comes from every
surface taking part, so a red wall tints the floor beside it and a lamp lights the corners it
cannot see. It builds up over a few frames and follows what moves. It needs a bridge built with it
(`./bcs build --editor --solari`) and an adapter with ray queries, which the bridge asks about
before turning it on and `Render.RayTracingActive` reports; turning it on makes every one of Bevy's
materials deferred for the whole app, which is why it is asked for when the app is made.
`SetRayTraced` reshapes the mesh in place the way ray tracing structures are built from, working out
tangents where it has none, so the entity keeps drawing it as before and the rays meet the
triangles the picture shows. A mesh with no texture coordinates, as a model drawn in plain colors
often is, is given coordinates of zero, so every mesh of a loaded model can be handed over.

The rays leave the light grainy, a few samples a pixel each frame, and the bridge filters the grain
away with a denoiser of its own, on wherever the lighting runs, since Bevy's denoiser is DLSS's,
which the bridge does not build. It is spatiotemporal variance-guided filtering. Each frame is added
to the pixel's history where the surface there is the same one, and what noise is left is filtered
in five passes that stop at edges, what the surface sends back by its color and its shine taken off
first and put back after, so a texture stays sharp. A still view is clean within a few frames. At
each of the feature test's views a filtered frame lies 1.6 to 5.3 levels of 255 from the mean of 256
grainy frames, where a grainy frame lies 8.9 to 17.6, and after a camera strafes past a pillar at
six meters a second the surfaces it uncovers lie 18 to 19 levels from their mean where a grainy
frame's lie 38 to 39 (`python3 build/denoiser-readings.py`, on an RTX 4070 Laptop GPU). On that GPU
it takes two thirds of what the lighting does, 1.9 ms at 1920 by 1080 in Bevy's own Solari scene
(`./bcs command render.timings` after `./bcs open --example solari --offscreen --size 1920x1080`),
and 2.5 ms where every pixel is filtered, which `TheDenoiserKeepsToItsBudgetAt1080p` holds within
3.2 ms. Its four settings start at the defaults of the paper that describes it (Schied and others,
2017), the history's clamp in frames and how far a neighboring pixel may differ in depth, in the way
it faces and in brightness before the filter stops taking from it:

<!-- compiled with:
-->
```csharp
Render.SetRayTracedDenoiser(true, new DenoiserSettings
{
    HistoryLimit = 16,                            // follows a changing light sooner, a little grainier
    DepthWidth = 1f,
    NormalPower = 128f,
    LuminanceWidth = 4f,
});
Render.SetRayTracedDenoiser(false);               // Solari's own picture, for a capture beside
```

![A grainy frame of the Cornell box beside the denoiser's](../.github/assets/denoiser.webp)

`Render.RayTracedDenoiserActive` says whether it is filtering. Bevy's ReSTIR, which reuses samples
between pixels and frames, is on as well, where Bevy leaves it off for a denoiser, since it leaves
the denoiser less noise to take away. Measured before the denoiser, it halved the noise between
frames, for about a millisecond more of a laptop's GPU at 720p. Bevy's other settings for the
lighting, the light samples, the bounces and the world cache, are fields of the camera's
`SolariLightingRef`:

<!-- compiled with:
EcsWorld ecs = null!;
Entity camera = default;
-->
```csharp
var lighting = ecs.Wrap<SolariLightingRef>(camera);
lighting.MaxBounces = 2;                          // fewer bounces, a cheaper frame
lighting.Restir = false;                          // more grain left, for a quarter of the rays' time
```

Bevy's path tracer draws a camera's whole picture from rays, following each pixel's light to its
end with no rasterizing and adding every frame's samples to the last, so a still view clears up over
seconds into the reference the lighting above is weighed against. It is for comparing rather than
for play, and an app asks for it beside the lighting:

<!-- compiled with:
Config config = new();
EcsWorld ecs = null!;
Entity camera = default, wall = default;
AssetHandle wallMesh = default;
-->
```csharp
config.RayTracedLighting = true;                  // when the app is made
config.PathTracer = true;

Render.SetPathTraced(camera, true);               // in the lighting's place
Render.SetRayTraced(wall, wallMesh);
ecs.Wrap<Mesh3dRef>(wall).Remove();              // drawn by the rays alone
```

Its rays meet only the meshes given to `SetRayTraced`, and what is rasterized under its picture is
drawn for nothing, so Bevy's solari example takes the raster meshes away, as the last line does.
Solari's passes and the cells its world cache holds are among Bevy's diagnostics,
`render/solari_lighting/lighting/elapsed_gpu` and `render/solari_lighting/world_cache_active_cells_count`
among them, which `DiagnosticsStore.TryRead` reads where `Config.GpuTimings` is on.

### Tracing rays of your own

A compute shader can trace rays against the same scene, for shadows, reflections or global
illumination of a package's own. It imports `bcs_ray` and compiles to SPIR-V, since Slang writes
ray queries for SPIR-V and not for WGSL:

<!-- compiled with:
using System.Numerics;
Entity camera = default;
-->
```csharp
var shadows = Shaders.CreateInstance(Shaders.CreateProgram(new ShaderProgramSettings
{
    Compute = "shaders/trace_sun.slang",
    ComputeTarget = ShaderTarget.SpirV,
})).Set("toward_sun", new Vector3(0.3f, 1f, 0.2f));

Shaders.SetPrepass(camera, depth: true, normals: true);
Shaders.SetViewImages(camera, new ViewImage("lit", ShaderImageFormat.R16Float));
Shaders.SetViewDispatches(camera, ViewDispatch.PerPixel(shadows, FramePoint.AfterPrepass));
```

```slang
import bcs_pass;
import bcs_ray;

uniform float3 toward_sun;
[format("r16f")] RWTexture2D<float> lit;

[shader("compute")]
[numthreads(8, 8, 1)]
void main(uint3 id : SV_DispatchThreadID)
{
    let size = passPictureSize();
    if (id.x >= size.x || id.y >= size.y) return;

    let depth = passLoadDepth(int2(id.xy));
    if (depth <= 0.0) { lit[id.xy] = 1.0; return; }

    let uv = (float2(id.xy) + 0.5) / float2(size);
    let from = passWorldPosition(uv, depth) + passLoadNormal(int2(id.xy)) * 0.01;
    lit[id.xy] = rayVisible(from, from + normalize(toward_sun) * 100.0) ? 1.0 : 0.0;
}
```

`rayTrace` answers the nearest triangle a ray meets, and `raySurfaceAt` unpacks it the
way Solari does, the position this frame and the last, the normal with the normal map applied,
texture coordinates, and the material's color, emission, roughness and metalness with its textures
read. The acceleration structure, vertices, transforms, materials and lights are Solari's, declared
in group two and bound to the bind group Solari builds each frame, so they follow the scene without
a copy. It runs where ray-traced lighting runs, in a bridge built with `--solari`, an app that set
`Config.RayTracedLighting`, and on meshes given to `SetRayTraced`, once the scene holds a light,
which Solari waits for before it binds the scene. A camera's own Solari lighting stays off unless
`SetRayTracedLighting` turns it on, so the rays can be the package's alone.

A ray scene of the game's own needs no Solari. It is built over a [geometry pool](compute.md#compute), each
pool mesh once, with entities in numbered slots placed where their transforms are every frame:

<!-- compiled with:
AssetHandle rockProxyMesh = default;
Entity boulder = default;
ShaderInstance occlusion = default;
-->
```csharp
var pool = Shaders.CreateGeometryPool();
var rock = Shaders.AddToGeometryPool(pool, rockProxyMesh);    // what the rays meet, not what is drawn

var scene = Shaders.CreateRayScene(pool, capacity: 1024);
Shaders.SetRaySceneInstance(scene, slot: 0, boulder, rock);   // follows the entity as it moves

occlusion.SetRayScene("scene", scene);
```

The shader declares `RaytracingAccelerationStructure scene;` and traces it with
`rayTraceIn(scene, ...)` or `rayVisibleIn`. A hit's `instance` is the slot and its `mesh` is
the pool mesh, so an instance buffer or a material buffer with the same entities in the same slots
describes what was hit, and `poolCorner` reads the triangle. Both take a mask after their two
distances, and an entity that casts no shadow leaves out `RayCastsShadows` from its instance's, so a
ray asking for that bit alone meets the meshes that cast shadows, as Bevy's shadow maps hold them,
and one given no mask meets them all. A mesh a compute shader
deforms in the pool is traced as it was until `Shaders.RebuildRayScene(scene, mesh)` builds it
again, and a scene stands until `Shaders.DestroyRayScene(scene)` takes it away, as one made again
with more slots takes the one it replaces. `Shaders.SupportsRayQueries`
says whether the device can build one, which takes ray tracing hardware on Vulkan or Mesa's
lavapipe, which traces on the processor. The scene fills an empty slot with a stand-in of mask zero,
which no ray meets, so a slot keeps its number whatever is empty before it, and lavapipe meets
nothing in an instance laid after such a stand-in, so a scene meant to be traced there fills its
slots from zero with none empty between them.

SPIR-V passed through reaches the driver without the checks WGSL gets, so a shader reading past a
buffer's end reads whatever is there. The bridge builds the layout from Slang's reflection, so
values are still set by name. The target works for any compute shader, whether or not it traces
rays, and on a backend other than Vulkan the SPIR-V is translated by naga, which reads ordinary
compute and not ray queries.

The feature test carries ray-traced ambient occlusion built this way, with no Solari. A plane, a box
and a sphere stand in for its hub's floor, cube and lamp in a ray scene, the level's walls left out
of it, a compute shader traces four short rays from every surface on screen
(`games/FeatureTest/assets/shaders/rtao.slang`), and the answer is written into the occlusion Bevy's
own lighting reads. Its panel's graphics page turns it on, and `./bcs command feature.rtao show` on
a running one paints the occlusion in place of the picture.

### The scene's distance field

A distance field of the scene around the camera holds, for each cell of a grid, how far its middle
is from the nearest surface of the meshes that cast shadows, below zero inside a mesh that culls its
back faces. A mesh Bevy blends at less than half its base color's alpha, as a scene's decal, stands
in it as nothing, since the surface it lies on shows through it as it is drawn. A ray steps through
it by the distance each point holds, never past a surface, on any GPU, which is how 3DEngine's
global illumination traces its rays, and the field is the first of that illumination's three parts:

```csharp
Render.SetSceneField(4, cellSize: 0.25f, budget: 1);  // four cascades, a quarter meter the finest
Render.SetSceneField(4, farCascade: 400f);            // and a far one reaching 400 meters ahead
Render.SetSceneField(4, triangleBudget: 65_536);      // splatting twice the triangles a frame
```

It lies in cascades of 64 cells a side around the camera the view is drawn by, each twice as coarse
and as wide as the one before, so four cascades of a quarter meter reach 16 meters across in the
finest and 128 in the fourth. A distance is exact within four cells of a surface and held at four
beyond. Each cell is painted the color of its nearest surface, its material's base color times its
base color texture's mean and its vertices' colors, its metal, roughness and emission times their
textures' means alike, with the way that surface faces and the share of its light it sends through
to its far side, which global illumination reads a ray's hit by, so a cascade takes 8 MB of the
GPU's memory. The cascades sit a third of their width ahead of the camera, eight of their cells
behind it at least, and move a few of their cells at a time as it moves. A far cascade after them,
where asked, has cells as wide as reaching its distance ahead of the camera takes, at least twice
the last counted cascade's, held to the camera's far plane, so a ray or a contact shadow that leaves
the counted cascades meets what lies far off.

A mesh drawn in the same place for eight frames is built into the cascades around it from its
triangles on the GPU, and one that moves, or is skinned, is stamped each frame as the box around it,
a frame behind it. A mesh painted again where it stands has not moved. One that has stood still for
eight frames is built in with its new paint at once, as a light put out, and one painted again
sooner, as a mesh whose texture loads after it was first drawn and paints it with the texture's
mean, once its new paint has stood for eight frames, the cascades that held it holding it as it was
meanwhile. A cascade is built again where the camera has gone past it or a mesh came or went, as
many a frame as the budget allows, the finest first, so a scene that changes a lot takes a larger
budget and a slow GPU a smaller one. A frame's builds splat 32,768 triangles at most unless
`triangleBudget` says otherwise, the meshes within a cascade nearest the camera first, a mesh at
least. A build of more goes on over the frames after, its cascade read as it was last built until
the build ends and the meshes not yet built in stamped as their boxes meanwhile, so hundreds of
meshes streamed in at once, on a teleport or a first load, are built over several frames rather than
stalling one. A closed wall thinner than a cell, or a mesh drawn with both its faces, is held half a
cell thick on either side of its middle, along its foot on a floor and its head under a ceiling as
along the rest of it, so a ray between the cells on either side of it still meets it, and a tunnel
one cell wide stays open along its middle. A probe left on the middle of such a wall, where the
field reads nothing on either side of it, is taken as inside the wall and passed over, so it lends
neither side's light to the other. A probe under a floor thinner than a cell weighs the foot of a
wall standing on the floor by its reach read between the texels nearest the way, so it lends the
foot what it sees under the floor evenly along the wall, a little, rather than in patches. Two
blocks that meet along an edge alone, as a wall's halves stepped a block apart, hold the cells about
the edge inside, so no light passes between them.

The library builds it with compute shaders of its own, compiled as a game's are, so the first run on
a machine with `slangc` fills the shader cache a shipped game reads. The debug overlay's renderer
lines say how many cascades are built and what it holds, and `./bcs command gi.state` says where
each cascade lies, what the frame built, splatted and stamped, the triangles left for the frames
after, and the memory it takes.

The field darkens the sun's light too, each directional light's, where it closes a surface off from
the light, traced toward the light from a cell and a half out and softened by how near a surface the
trace passes, so a shadow is soft where what casts it is far and hard at its foot:

```csharp
Render.SetSceneFieldShadows(FieldShadows.PastShadowMap);   // the default, or Everywhere or Off
```

Past the shadow map's reach alone, by default, the ground beyond the map's last cascade is still
shadowed and the map's own shadows keep their edges, and everywhere the two darken a surface
together. Bevy's lighting takes no share of a light from outside, so the light Bevy gave a surface
is worked out again from the camera's G-buffer as Bevy works it out and taken back from the lit
picture before anything transparent is drawn. That needs the G-buffer and a picture in high dynamic
range, so while the shadows are on the camera the field lies around draws Bevy's materials deferred
and keeps its picture in floats. The light is taken back through the camera's atmosphere as Bevy
dims it, so a sun under the horizon, which the atmosphere puts out, has none taken back. A surface's
clearcoat and anisotropy and a light's texture are not worked out again, so where a surface has them
the light taken back differs.

`Render.DrawSceneFieldWindow()`, called each frame inside a system while ImGui runs, draws the field
in a window of its own, with its settings, the contact shadows, a slice across X, Y or Z of a cascade
through the eye or a chosen cell, and what `gi.state` says. In the slice a point inside a mesh is
red, its surface black, and the open space gray in bands a cell apart, so a wall, a gap the field
closes and a mesh left out all show. The feature test's debug page turns it on, here at its gallery
seen from above in the second cascade, the Cornell box at the top, the wall of spheres below it and
the court's walls round them:

![The scene field's window at the feature test's gallery](../.github/assets/scene-field.webp)

### Global illumination

Global illumination lights each surface with the light the others reflect onto it, a red wall's
color on the side of a white block beside it, traced each frame through the scene's distance field
on any GPU, as 3DEngine's radiance cascades trace it:

```csharp
Render.SetGlobalIllumination(GlobalIllumination.Medium);   // Off, the default, Low, Medium or High
```

Probes stand in cascades around the camera, eight a side in each of the field's cascades, each
tracing an octahedron of directions over a stretch of distance, the near light by many close probes
and the far light by fewer wide ones, and the cascades are merged from the last down. A ray that
meets a surface brings back the color the field painted the cell with times the sun's light, the
sixteen nearest point and spot lights' and the light that reached it the frame before, so every
frame adds a bounce, and a ray that meets nothing brings back the camera's ambient light, or the
world's. `Low` traces two cascades and `Medium` and `High` four, so their probes reach as far as the
field, `High` finer in direction from the second and `Medium` from the third, and where the program
asked for no field one is built at four cascades of a quarter meter. An emissive surface lights the
scene as well, its light brought back by the rays that meet it, and a small emitter, as a lamp's
panel or an emissive block, is carried as a light of its own, its light reaching each surface from
its box and shadowed through the field, the brightest few at a surface one by one and the rest in
groups by their way from it, so many dim emitters light a room as one of their light together does.
Nothing is baked, so lights and meshes move freely.

A ray's hit and a pixel take the probes' light as the surface there gathers it, each probe's light
moved along the probe's own ray to that surface and every patch its rays met turned toward it, so a
closed room's bounces add up to its path-traced reference's, within 5% on most faces in rooms 4 to
16 meters across and within 3% in a closed Cornell box, where read at the probes each bounce came
back about 5% over. How the probes' layers stand against a low room decides some of its light, as
the tests' grazing floor shows, a room 3 meters high whose lamp hangs under its ceiling reading 89
to 105% of its reference's indirect light as it is lifted against the probes' grid. A space whose
light comes mostly from bounces past the first, as a tall white hall or an alley at night, reads its
light 8 to 49% under its reference.

Bevy's lighting takes no indirect light from outside and lights every surface from all around as
though the open sky stood over it, so on the camera global illumination lights, Bevy's ambient light
and the camera's environment map are turned off once a pass of the library's own is ready, and that
pass, after the opaque surfaces, gives each surface its diffuse color times the light the probes
around it hold. Nothing is drawn that must be taken back, since taking back a light many times the
one given in its place leaves a little of it behind, more than a shade's own light. Past the last
cascade the light from all around is the ambient light over a ground lit by the sun, as much of it
as the sun lights along the surface's normal short of the next surface, so a far wall in shade under
a low sun takes the sunlit ground past its own shadow. The ambient light reaches the probes as
Bevy's lighting returns it from a surface facing the view, so an open floor reads as it does without
global illumination. As the contact shadows above do, the pass needs the G-buffer and a picture in
floats, so the camera draws Bevy's materials deferred while it is on. An environment map lights the
probes too, its light along each ray that leaves the scene, so a closed room under a bright sky is
dark inside where Bevy's own lighting would light it through the walls. A reflection probe or an
irradiance volume the camera stands in still lights what it holds as Bevy gives it, which the pass
takes back. A glossy surface reflects what is around it, traced through the picture and the field
below a roughness of a half, and above it the light the probes around it hold along its mirror way,
so a closed room's rough walls reflect one another and its polished floor shows no sky. Past the
probes it reflects the environment map along the way Bevy reads it, the mirror way bent toward the
normal as the surface grows rough, and the ambient light as Bevy's ambient term reflects it. Bevy's
screen-space ambient occlusion is left as Bevy gives it.

A surface drawn forward, which the G-buffer does not hold, as glass and anything blended, is lit by
Bevy's lighting alone, which on that camera gives it no ambient light and nothing of the camera's
environment map, so it reads darker than the surfaces around it in the open. A tree's leaves and the
grass read the probes themselves as the pass reads them, their light and their gloss's reflection
along the mirror way, and the light from all around past them.

A surface may let a share of the indirect light through each meter of its depth, as a canopy's
leaves do, which the probes' rays cross where they would stop at a solid surface, keeping that share
of their light a meter and taking the rest from the surface, through four such surfaces at most:

```csharp
Render.CreateMaterial(new MaterialSettings { BaseColor = (0.2f, 0.35f, 0.1f, 1f), LightThrough = 0.5f });
```

The field paints such a surface as it paints a solid one, with its share in its colors' alpha, and a
floor under it takes the share of the sky's light it lets through rather than lying as dark as under
a roof. Under a slab twenty meters across two and a half meters up letting half through a meter, a
floor takes 0.32 to 0.44 of the sky's light a solid slab holds back, and 0.24 five and a half meters
up, where the slab's depth along each way gives 0.36 and 0.41, as
`AFloorUnderASlabThatLetsLightThroughTakesTheSkyLightItsShareLetsThrough` reads it. A frame where
nothing drawn lets light through traces with a build that leaves the crossing out, so its light is
what it was before any surface let light through. A planted tree's leaves let half through a meter
of a crown as dense as the presets', and a double-sided surface letting light through, as leaf cards
are, is held cell by cell by the area of its cards in each, so a crown's sparse edge passes more of
the sky than its core. A probe's ray lights what a crown stops where the crown's leaves stop it, and
a probe among a crown's leaves is not taken for one inside a mesh, so the probes about a crown hold
the light its leaves scatter between them. A surface that sends a share of its diffuse light through
to its far side, its `DiffuseTransmission` times its texture's alpha over the texels its base color
shows, is lit as Bevy and the leaf material light it, that share by the light reaching the side away
from the ray and the rest by the side its face looks out of, so a sunlit leaf seen from outside its
crown sends back what its lit side keeps rather than its whole color. The field holds the share in
an image of its own, a half float a cell.

Beside the probes in cascades stands a probe for every few pixels of the picture, every 16 at `Low`,
12 at `Medium` and 8 at `High` up to a picture of 1080 rows and further apart as the picture grows
past it, 11 at `High` at 1440p and 16 at 4K, on the surface the camera's depth shows there, so their
count and their cost hold near 1080p's on a larger screen. Each sends sixteen
rays through the depth and the field as far as twice the first cascade's probes are apart and takes
the cascades' light past that, so the light under a table, in a corner or where a wall meets the
floor is seen at the size the picture draws it. Their light is blended with the probes around on
like surfaces and with the frame before's, and a pixel blends the probes around it that stand on a
surface like its own. In the bounce rooms of the tests the Cornell box's floor reads 3.5% over its
path-traced reference with them where 12.8% without, and the thin walls' seams, which the cascades
lit, go dark, though on a plain wall their light lies in streaks a tile wide. In a Cornell box at
1280 by 720 with one small emitter they take 1.4 ms of an RTX 4070 Laptop GPU at `Low` and 1.6 at
`High`, and the pass reads them in 0.54 ms at its median. A small emitter's light on the picture is
read from what the probes around each point see of it, so a pixel pays the same however many are
lit. A game whose art shows their tiles, or that has no time for them, leaves them out:

```csharp
Render.SetGlobalIlluminationScreenProbes(false);   // the cascades' light alone
```

Every surface then reads the cascades' light alone, smoother and coarser, and where a small emitter
is carried the probes stand for the glow lights alone, marching to them once a tile and tracing no
ray. `./bcs command gi.screen off` does the same on a running app.

In a Cornell box on an RTX 4070 Laptop GPU the probes take about 0.9 ms at `Low`, 1.2 at `Medium`
and 1.4 at `High`, and the pass 0.23 ms at its least at 1280 by 720 and 1.1 at its median, or 1.3 ms
with a small emitter's light over the whole view. `./bcs command gi.state` says what the probes
hold, `gi.set` changes the quality on a running app, and the feature test's graphics page has a row
for it.

`./bcs command gi.reference shots/reference.png 256` path traces the camera's picture through the
GPU's rays where it has them, every face lit as Bevy lights it and scattering by its gloss and its
diffuse share, each face past the first keeping for its diffuse share what its gloss leaves, and
`gi.compare shots/reference.png` says how far the picture lies from it, region by region, with a
picture of the difference beside it and the picture's own light as `reference.png.frame.pfm`, which
a reading over a part of a wall or a box of the view sums as it sums the reference's. A face is
painted its material's factors and its base color, metallic and roughness, diffuse transmission and
normal map textures read where a path meets them, at their largest level, the camera's paths spread
across each pixel averaging a far face's texels as the picture's coarser levels do, and its emissive
texture at its mean, as the field paints it. The textures are bound as one array where the device
indexes one as its threads differ, and as fewer separate textures elsewhere. A blended face, as a
scene's decal, stops a path in the share of its alpha and is passed from behind where Bevy culls its
back, so the reference shows it over what lies behind it as the picture blends it, and a shadow
passes one lying within 2 cm of the face it falls on, as Bevy's shadow bias leaves the floor under a
decal lit. Given `true` after its count of bounces, as
`gi.reference shots/reference.png 256 -1 true`, it traces leaf by leaf, a pixel's light that of its
paths meeting a leaf or a grass card first, and the comparison reads only the pixels its paths found
all leaf, since a far crown's pixels hold more of the sky between its leaves in the reference than
in the picture, whose leaves keep their share of a card in the distance. A mesh a shader places as
it draws, as particles drawn from a buffer are, is traced where its own corners lie, so it is hidden
for a reading. A mesh of a visibility range, a tree's levels among them, is traced at the level the
camera's distance gives, as the picture draws it, and the reference's answer says how many textures
went past those it binds and were taken at their means, the base color textures that say where a
cut-out or blended face lies bound first, and how many trees were not dressed yet, since a reading
taken before a scene's trees stand reads a scene with fewer.

---

Before this, [Reflections and the sky](sky-and-reflections.md).
Next, [Images and the window](window.md).
Bevy's own examples of this, and which are written in C# here, are in
[EXAMPLES.md](../.github/EXAMPLES.md#3d-rendering). Its calls are each a line in the [cheatsheet](../CHEATSHEET.md#drawing). The [guide's contents](../README.md#guide) list every page.
