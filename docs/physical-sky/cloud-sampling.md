# Cloud sampling and motion

## Ray integration

The weather-cloud view clips each ray to the cloud shell, scene and trace range. Its base spacing is `(3 + distanceMetres * 60 / 16384) * marchStepScale` metres. A lighting interval spans 1.8 base spacings in Quality and four in Performance. Three equal strata contribute independently to optical depth. The fraction of incident light first intercepted in each stratum determines the position and material used to evaluate lighting for the interval.

Each density probe moves within its own stratum. Within 250 m it uses the legacy frame-varying hash. Farther out it uses the legacy spatial hash at the full-resolution checkerboard pixel, so its phase repeats at every visit. The weather ray accumulates the legacy visible-density motion moment at each unjittered stratum entrance. The checkerboard represents 16 native pixel phases in both modes.

For finite column maps the marcher clips the empty prefix against the weather height bounds. The lit column path also probes 256 depth bins along two fixed rays per 32 × 32 native pixels. A density or near-interface hit marks a bin. Expansion over neighbouring tiles and one depth bin on each side protects nearby rays. A ray advances by whole march intervals across estimated gaps, preserving its step phase. An isolated narrow sheet can still fall between the guide probes. The other weather paths evaluate the three strata directly.

Both modes sample the first 250 m toward the sun in the world density field. For a full 250 m path the two probe distances are 31.25 m and 156.25 m. The solar interval sets the noise footprint. All disk rays share the near column, so fully extinguished native and reduced far beams can return zero before evaluating it. Each occupied lighting interval samples the beam, sky and world light fields at its representative collision. Reusing the beam across successive intervals switched the refresh positions with the native checkerboard phase and left a four-pixel pattern in bright areas.

Each diffuse cell contains a 2 × 2 × 2 array of solar subcells. Each subcell records its optical depth and density-weighted incident solar luminance. Beams traverse the subcells in order, attenuate over their actual chord lengths and deposit absorbed power in the enclosing diffuse cell. The diffuse solve uses the volume-averaged extinction of those same eight subcells.

Each update retains the published wind-relative grid origin while it covers the new focus within the allowed margin. The root reserves room for the trace radius. Refined grids normally allow six cells of travel. At low solar elevations, half a root cell of height uncertainty can project beyond this margin. Along the affected horizontal axis the first refinement allocates up to a quarter of its width toward the light and reduces its travel margin accordingly. The solve recomputes lighting on that layout. Returning the camera to a previous position can leave a different valid grid origin within the margin.

Each refined transport grid receives distant light from its parent on planes fixed to the wind-relative lattice. Along a sweep the planes are two parent cells apart on the stepping axis. Adjacent segments share the same scattering in the intervening fine cells. Their incident radiances differ only by the attenuated difference at the boundary. Blending these segments lets a world point keep its nearby scattering as the camera moves the grid.

The far solar column and the hemispherical sky field share a wind-relative XY lattice with curved altitude slices. When the camera crosses a tile, overlapping texels transfer at integer offsets. Newly exposed strips integrate their own columns. The indirect field uses the same alignment and a 12 km margin for incoming light paths. It retains both directional moments in the overlap and refreshes the usual two altitude slices during a scroll. The sun volume interpolates cube-root optical depth and cubes the result before evaluating transmission. This reduces darkening where a filter footprint straddles a clear ray and an opaque one. The phase function follows the scattering angle at the cloud. Terrain, scene shadow cascades and upper-cloud shadows attenuate incident light at the receiver.

Direct transmission follows Beer–Lambert extinction to the end of the ray or to half the smallest positive R16_FLOAT value. An optically thick cloud can therefore extinguish a bright solar disk completely. When remaining transmission falls to 0.001 the weather marcher can omit further cloud-source lighting while accumulating extinction. Diffuse transport has a separate coefficient for in-scattering.

Authored local volumes use a separate distance-based marcher. The main-view volcanic path keeps both modes at the same spacing within 512 m. In Performance the spacing increases smoothly to twice the Quality spacing at 3 km. Both modes still evaluate the plume material at each sample. Cubemaps have a separate sampling budget.

## Wind

Wind speed is metres per unpaused second. `PhysicalSky::Reset` integrates the
normalized horizontal direction and speed once per frame using
`RE::GetSecondsSinceLastFrame()`. Displacement and elapsed time accumulate in
double precision, independently of render passes and history validity. A zero
direction retains the positive-X fallback; zero speed stops translation at its
current position. Speed or direction changes affect subsequent displacement,
without re-evaluating earlier motion. Paused frames do not advance either state.

The GPU receives displacement in game units. Density queries subtract it before
converting to noise coordinates. NDF height/modeling, shape noise and its XY warp
share this translation. Cirrus patterns use high-cloud displacement; cirrus
weather uses its generator offset and is sampled without another translation.
This shared transport of static weather maps is a project adaptation; the
generator's weather offset remains a separate authoring input. It does not
reproduce independently animated weather and detail wind fields.

Main-view, cubemap and shadow passes read the same displacement. Reprojection
subtracts the displacement since the previous successful history capture from
the current cloud position. This delta is computed in double precision before
conversion to game units. Clearing history does not reset wind. History gaps
are measured in seconds, with a 0.25-second rejection threshold.

## Full-resolution 16-phase reconstruction

`CloudTemporal.hlsli` traces one actual full-resolution pixel from each 4 x 4
block. A 16-entry permutation visits all offsets. The compact trace textures
have dimensions `ceil(width / 4)` by `ceil(height / 4)` and store those rays;
they do not define a lower-resolution camera or pixel footprint.

History and resolved output both have full framebuffer dimensions. Each frame
reprojects history using cloud depth, the previous successful
capture's view-projection matrix and position, and wind displacement.
The traced ray uses the current frame's inverse view-projection matrix.
These two matrices include the projection offsets of their respective frames.
The active viewport comes from the draw's per-frame DR parameters and the cloud
texture allocation. Ray, depth and motion UVs use that same coordinate system.
History stores the previous successful capture's viewport extent, including its
fractional part, and clamps taps to that capture's integer active bounds. DR size
changes retain history and do not reset cubemap accumulation. Trace dispatches
cover only the current active region.

Both modes run the reconstruction from revision `363ac0246` at trace scale one.
The traced phase uses its native sample with a weight from one half at rest to
one with image motion. Untraced pixels retain bilinearly reprojected history
while their background depth matches. The standard path also tests visibility
using the local depth range and motion. Current weather and local volumes
supply their displacement in world space.

Four trace neighbours supply the current estimate. Both modes reject taps with
mismatched scene depths and search a 6 × 6 trace window when necessary. Topology changes,
shader/texture reload, time reversal and gaps over 0.25 seconds invalidate
history. Snapshots and the phase index advance only after main and cubemap
reconstruction complete.

The 64 x 64 x 6 cubemap follows the same schedule: 16 x 16 actual rays on every
face, then per-face full-resolution temporal reconstruction. Cube history is
sampled as a cube to cross face boundaries. It compensates camera translation
and wind, independently of screen rotation. Depth is stored as an
opacity-weighted moment for cube filtering; metadata W is reserved. Steady-state ray count
is 1,536 per frame, versus 8,192 for the former two-full-face schedule.

The NDF volume and cirrus sheet contribute to one representative motion depth.
Parallax between layers, disocclusion and rapidly changing light still
need runtime assessment; one depth cannot represent arbitrary multilayer motion.

## Resources and validation

Cloud parameters use a 1,360-byte constant buffer at compute b1. CPU members
follow HLSL 16-byte register packing, including the row-major history matrix.
Shared textures occupy t1–t12; t0 is unused. Ambient hemisphere normalization
and unattenuated ground radiance are evaluated once per ray. Sunlight and
ground-column transmittance remain positional evaluations at occupied samples.

Transmittance is scalar R16_FLOAT. Trace, output and history radiance all use
RGBA16_FLOAT with equal RGB precision; metadata uses RGBA16_FLOAT. Full-resolution
outputs and history swap ownership after unbinding their views. Screen storage
is 37.125 bytes per framebuffer pixel before dimension rounding, excluding
shadows and atmosphere resources.

Static/CPU checks cover the buffer contract, 16-phase coverage (including odd
sizes), native pixel recovery, all cube texel orientations, ordered interval
coverage, Beer integration and edge-depth moments.
No C++ build, shader compilation, GPU render or timing is part of these checks.

## Checking a visible band in a capture

Choose the crop on the presented image and follow the same pixels through
cloud trace, history, cloud composite and present. Inspect transmission and
radiance separately. In frame 36067, transmission is zero throughout the
448 × 320 backlit crop beginning at (2280, 1152). Its curved bands are visible
in cloud radiance. A test restricted to partially transmitting rays misses
this part of the image.

For a static native-ray comparison, hold the captured projection fixed and
place each of the 16 trace phases at its native pixels. For a history
comparison, replay the captured projection jitter and feed back the outputs of
the production reconstruction. Evaluate both against dense integration on
matching rays. Return the test crop's RGB radiance and transmission to the
captured cloud composite and read the presented RGB pixels. First substitute
the capture's own values and check that those pixels reproduce the original.
This retains the scene background, exposure and post-processing when comparing
edge detail.

## Reference

[Nubis Evolved, SIGGRAPH 2022](https://advances.realtimerendering.com/s2022/SIGGRAPH2022-Advances-NubisEvolved-NoVideos.pdf):
slides 39, 48, 54, 59, 157 and 187. Curved interval ordering,
phase permutation, cube history and storage formats are adaptations for Physical Sky.

Physical Sky uses the BA channels to displace a moist lobe. On a mixed flank, a narrow range of the RG field defines a folded sheet that can extend beyond the receding lobe into the gap beside it. Each finer band inherits the local mixing state and displaces a narrower part of the same interface. Water content rises more steeply inside a coherent lobe than inside a diluted sheet. The outer limits of each band stay fixed, and the density of a wet core has a lower bound. Both the lobes and the sheets move with the underlying cloud coordinates. [Nubis, Cubed, SIGGRAPH 2023, pp. 87–118](https://advances.realtimerendering.com/s2023/index.html)

Transported and shallow column fields use three NVDF bands. Baked weather profiles already supply a Worley parent and use the two shorter bands. These rules approximate entrainment and evaporation for rendering. The channel thresholds and displacement limits are texture calibrations.
