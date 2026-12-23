# Storm instances

Physical Sky loads independent instances from
`Data/Textures/PhysicalSky/Storms/<ID>/Instance.json`.
The Clouds page exposes **Storm Instances**: select an instance, edit it, and
use **Save instance**. **New instance** creates a disabled instance;
**Reload instances** rereads the files. These files are distributed with
Physical Sky and do not occupy the preset browser. Each instance belongs to a
worldspace. Several instances can be active in the same worldspace.

## Trying the two examples

- **RedMountain** is enabled in `DLC2SolstheimWorld`. Check the vent against
  the mountain, then change the low wind and watch the canopy turn gradually.
- **Supercell** is disabled by default. Set its centre in Tamriel, enable it
  in **Storm Instances**, and save. The example starts at the world origin.
  You can also add it to **Supercell Storms** in a scene. Scene transitions
  fade the cell's extinction and influence together. Volcanic instances
  follow their own enable switch so that geometry replacement stays stable.

Positions and sizes are in metres. Multiply Skyrim world X/Y by 0.01428 to
get `center`. Subtract the atmosphere base from world Z before converting
to `altitude`. The vertical scale is `height`. The two modes interpret
`radius` differently.

## Supercell

The footprint radius sets the scale of the whole cell. The rotating tower
occupies part of it. `coreHeight` sets the nominal cloud base as a fraction of
the span, capped at 0.78 to leave room for the top. A local lowering forms
the wall cloud. The rising tower feeds a spreading ice anvil and can overshoot
it near the strongest lift. This follows the [NWS description of supercell
structure](https://www.weather.gov/ama/supercell) and [overshooting
tops](https://forecast.weather.gov/glossary.php?word=overshooting).

Set the high and low cloud velocities equal to see a nearly symmetric anvil.
Increasing their difference tilts the tower and favours downwind spreading.
The root stays at the instance centre. Increasing `updraft` speeds the
rising material and reduces the time available for wind deflection.
`rotation` sets the sign and speed of the rotating updraft. The upper wind
carries the ice independently. This is a prescribed mature cell. It does
not simulate a cold pool, generate precipitation or spawn tornadoes.

## Volcanic

The radius sets the scale of the spreading plume. The vent radius is 8.5%
of this value. `height` sets the scale of the rise. The neutral buoyancy
level is prescribed at 79% of the span, and individual billows can rise past
the nominal ceiling. `updraft` controls the rise speed in metres per second,
with a minimum of 1. Use `rotation` to adjust the rolling of the billows.

The jet entrains horizontal momentum from the wind as it expands.
`windInfluence` scales this coupling and `topOffset` adds an XY offset in
metres, reaching its full value at the umbrella. Red Mountain uses a wind
influence of 1. Higher sections respond more slowly to wind changes.
Mean particle concentration decreases with increasing flow area and varies
inversely with rise speed. Dense rolling heads hold more ash than the
cross-section average. The umbrella spreads laterally, thins and loses
ash downwind. These approximations draw on the distinction between the
buoyant column and umbrella in [volcanic plume modelling](https://www.usgs.gov/publications/inter-comparison-three-dimensional-models-volcanic-plumes).
The separation of column, top and trail also follows the Laythe pyrocumulus
example in EVE's StockVolumetricClouds. The model does not solve eruption
thermodynamics or predict ash deposition.

## Appearance and composition

`density` multiplies reference extinction in inverse metres, 0.060 for a
supercell and 0.12 at a volcanic vent. Both examples use 0.75. Tune this
control first when migrating a custom instance. `albedo` controls the
fraction of extinction that scatters light. `emission` supplies linear
RGB radiance with an exponential falloff set by `emissionHeight` as a
fraction of the height. View and sun extinction settings still apply.

`strength` fades the instance and the amount of background it replaces.
Overlaps are resolved in folder name order, with earlier names taking
priority. Only material present at the sample can replace weather. Clouds
below an anvil remain visible. Motion follows each material's contribution
to extinction, and pausing freezes both advection and wind response.

The main view evaluates the ordinary weather image over the whole screen.
Tiles and the screen rectangle only cull local work. Inside them the local
march stops at the back of the instance bounds. It tracks local transmission
`Ts` and the local opacity `As` visible through intervening weather separately.
Given the weather transmission `Tw`, the remaining weather opacity is
`clamp(1 - Tw Ts - As, 0, 1 - Tw)`. A ray without local opacity copies
the original weather sample exactly.

When a local volume is visible, the full weather pass records a split
distance 30% into the nearest padded interval for rays with weather
on both sides. It stores the float bits in the R32_UINT scratch texture
later reused for upper-cloud tiles. A second dispatch of the same shader
rejects rays without a positive split and integrates the rest up to that
distance. This keeps FXC from inlining the entire weather march twice.
Without a visible local volume, weather uses one dispatch and skips the
scratch texture. The foreground colour and opacity go in the unused
motion target. The local pass multiplies the weather image by `Ts` and
uses the foreground colour per unit opacity for the remaining visible water.
If the two marches disagree substantially on foreground opacity, the
estimate blends back to the whole column. A single split cannot resolve
several interleaved storms. The local pass restores the motion target
before reprojection.
The pass reuses the voxel and upper-cloud composition targets before
temporal reconstruction.

The CPU and shaders must agree on the weather pass in b3 and the scratch
texture in u4. Deploy them together. The five reconstruction variants use
`CLOUD_REPROJECT`. Their code lives in `CloudTemporal.hlsli` so editing
history reconstruction leaves the main-view shader cache entries valid.

## Lighting and path-tracing calibration

The local view and cubemap integrate the mixed material with `EvaluateCloudSolarInterval`. The native beam and the reduced
forward-scattered beam have separate optical depths. The narrow-lobe LUT
uses the weather albedo. Accumulating scattering optical depth along the
view and rescaling the LUT distance preserves the expected collision count
when the ray enters absorbing ash. Sky light uses the weather transport
field and native view opacity. The authored voxel pass retains its own
finite-slab calibration.

Weather, local volumes and the upper layers share one 4 × 4 screen grid.
Both presets visit all 16 pixels in a cell over a cycle. At 3840 × 2160
the main view traces 960 × 540 rays per frame. Each ray updates its own
phase pixel directly. The remaining phases reproject history, with
visibility clipping on the standard reconstruction path.
The output and history remain at render resolution.

The volcanic view takes 8 m steps at the visible front. Only the first
interval varies with screen position, between 47% and 97% of a step.
Below 36% transmission the step grows continuously to 40 m. Local
shading stops at 0.1% transmission. Rays covering the solar disc and
its reconstruction footprint continue integrating extinction until
the beam rounds to zero in R16_FLOAT or leaves the volume. Outside
the disc, the extinction cutoff also accounts for HDR weather behind
the ash. A bright forward-scattering halo needs more attenuation than
a dark background at the same transmission. The local
and weather transmissions multiply directly. Near the disc, reprojection
caps history at the largest transmission in the current 2 × 2 footprint.
A dry probe can skip up to 48 m.
If the next probe encounters the ash margin or
nonzero extinction, the march returns to the start of the gap before
integrating light. Small isolated features between dry probes can still
be missed.

The local view resolves lit receivers out to 540 m with six probes
in volcanic-only scenes and nine in mixed scenes.
It adds the difference between the weather columns at the two endpoints
to the local optical depth. This keeps the probe loop independent of the
cost of sampling the weather field. Cubemap rays retain distance-dependent
probe counts and sample the mixed medium. For normalized index `u`,
ash receivers in the main view use the distance fraction
`u² (1.1 − 0.1 u)`. Other local receivers use `u² (0.45 + 0.55 u)`.

A plume front can cross a whole solar interval between probes. Averaging
the two clipped densities would assign half of that interval to the ash
regardless of the crossing position. The probes use the receiver's noise
level and keep the signed ramp coordinate `x`, where 0 and 1 bound the
transition. For `t = saturate(x)`, the primitive of the cubic coverage
is `F(x) = t³ (1 − t/2) + max(x − 1, 0)`. A linear change in `x` gives mean
coverage `(F(b) − F(a)) / (b − a)`. Estimate the fully occupied extinction
at the midpoint of the covered fraction. Use trapezoidal integration for
nearly equal coordinates, unmatched endpoints, overlapping instances
and supercells.

The same optical depth supplies both beam transmissions and the local
estimate of broad incoming light.
The latter replaces the weather field in proportion to local extinction.
A fully local sample skips the broad solar transport lookup. No per-instance light
volume or calibration texture is required.

For the local estimate let `w` be single-scattering albedo, `m` the
view/light cosine, `t` the measured solar depth and `h` the local
extinction times the MS boundary width, saturated to [0, 1]. The extra
incident radiance per unit of incident solar irradiance is

```text
a = saturate((1 - w - 0.001) / 0.179)
w h (A + B max(0, m + 0.3)^2) exp(-(0.07 + 1 - w - 0.05 a) t) / (4 pi)
```

The fit interpolates (A, B) from (0.961, 1.942) for water to
(0.241, 1.180) for ash using the absorption fraction `a` above. The local sky weight is `w / (1 + 15 (1 - w) h)`.
These corrections depend on material properties. Both shapes retain
the same droplet phase model. The fit estimates missing light locally
and cannot exchange radiance between distant lobes.

### Reference and error

Export 8 m extinction cells from the two example shapes, each in calm
air and with 5 and 10 m/s lower and upper winds. Use a 20 µm phase fit,
albedos 0.82 and 0.999, a black lower hemisphere and a unit directional
source. Trace orthographic rays along +Y. Sample the first collision
by inverting the 4 m view integral, then use delta tracking in the
trilinear density field with next-event estimation and HG/Draine
sampling. Record solar single and multiple scattering independently.
Sky escape uses a unit upper hemisphere. Omit atmosphere and emission.

Fit the two broad coefficients by least squares on the residual after
the native and short forward terms, with 4 × 4 ray blocks weighted
inversely by total reference solar radiance per image. The four fit
directions have (Y, Z) pairs (−0.55, 0.55), (0.10, 0.68), (0.72, 0.39)
and (−0.15, 0.96). Two additional exploratory pairs were (0.42, 0.28)
and (−0.80, 0.32). The independent check used (−0.35, 0.78),
(0.58, 0.46), (−0.66, 0.24) and (0.22, 0.85). In each set X alternates
negative and positive with unit-length directions.

For validation each 128 × 64 image uses 32 m ray spacing and 192 batches
of 1,024 paths per occupied ray. The D3D11 probe uses 8 m view steps,
the production local light probes without reuse, and a starting distance
of 1,100 m. Sum unsigned errors of the **block sums** and divide by
total reference radiance. The two wind cases and four held-out directions
are pooled for each material. Rare forward events introduce visible
Monte Carlo noise, especially in dark ash.

The comparison uses the earlier four-step shadow reuse and fitted
lighting as its baseline. Both columns use the same density samples.

| Solar component | Plume with reuse | Plume per receiver | Cell with reuse | Cell per receiver |
| --------------- | ---------------: | -----------------: | --------------: | ----------------: |
| Single          |            21.1% |               6.1% |           14.4% |              3.6% |
| Multiple        |            22.1% |              22.1% |           30.2% |             27.1% |
| Total           |            18.8% |              18.6% |           28.8% |             26.1% |

The separate uniform-sky check gives 42.0% block error for ash and
14.0% for water. Spatial sky occlusion in thick ash remains approximate.
The reference covers isolated shapes at the default settings. Dense
overlap, other particle sizes and the in-game sky field need separate
evaluation.

## Optional resources

The two modes work without maps. `asset` and `coreAsset` resolve relative to
the instance folder. Use `.` for files beside the JSON, or subdirectories to
keep pairs separate. Each configured pair needs valid `Height.dds` and
`Modeling.dds` files. A missing or invalid configured pair disables that
instance.

| Field       | Height RG                              | Modeling RGB                      | Modeling A         |
| ----------- | -------------------------------------- | --------------------------------- | ------------------ |
| `asset`     | Decode as RG minus 0.5 plus coreHeight | Coverage / top type / bottom type | Template influence |
| `coreAsset` | Normalized bottom / top                | Coverage / top type / bottom type | Reserved           |

`backHalfSize`, `backRotation` (degrees) and `mirrorBack` transform the back
template. In a supercell the template adds material to the tower. A supplied
core replaces the analytic tower and anvil, using the profile LUT within the
authored height interval. Core texels with a valid interval take precedence
over the back. An optional single-channel linear `Pattern.dds` beside the
JSON perturbs the analytic footprint. Otherwise the cell uses weather noise
slot 2. Use broad patterns to avoid vertical streaks.

In a plume the maps modulate material supply around the moving centreline.
The swept carrier defines the surface, keeping the plume connected when
wind moves the cap outside the original map footprint.

## Validation

Check the main view, projected shadows and reflections with each instance
alone and together. For timing comparisons, hold camera and weather fixed
and measure absent, off-screen and visible cases. The main view restricts
local sampling to tiles intersecting the receiver bounds. Only local
receivers launch probes, which can reach past the tile boundaries.
Reflections and shadows can still include an off-screen instance. Water in front of the first local volume uses 24 m steps. The local step
is capped at 8 m in both modes.

## Geometry replacement and the Red Mountain instance

An instance can supply any combination of these exact-match rules (OR semantics):

- `replacementReference`: the original single `0xFormID~Plugin` reference.
- `replacementReferences`: additional references in the same format.
- `replacementNodes`: node names, matching the geometry or any ancestor.
- `replacementTextures`: effect source-texture paths, case-insensitive and treating
  slash directions equally. These are full paths, including `textures\`.

Rules only apply while that instance is active in its assigned worldspace.
Reference and node matches cull in `BSCullingProcess::AppendVirtual`. The effect
property's `GetRenderPasses` also rejects matching geometry before it produces
render passes, covering ordered sky effects that bypass the culling queue.
Nothing changes reference enable states, save data or persistent scene flags.
There is no replacement pixel-shader discard. The Red Mountain rules include
the root name retained by the local DynDOLOD resource and the three plume textures,
so cloned references do not depend on a fixed DynDOLOD-generated FormID.

The included `Storms/RedMountain/Instance.json` is scoped to `DLC2SolstheimWorld` and replaces
Dragonborn's persistent `VvardenfellPlume` reference. Its centre is derived from
that reference's translation using `1 Skyrim unit = 0.01428 m`. The original
NIF's local Z range (-10190.08 to 105101.46 units), placed at Z=43113.67,
gives a 1646.36 m span; its base also subtracts Solstheim's 256-unit
atmosphere zero. Its maps are locally authored. No original mesh is bundled.
