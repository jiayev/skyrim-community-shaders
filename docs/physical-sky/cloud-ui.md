# Volumetric Cloud UI

The Clouds page is organised around how a weather artist builds a sky, not around the shader's
constant layout. The page keeps the most-used controls open, folds global or legacy controls away, and
shows a live altitude profile so the deck and cirrus heights can be read at a glance.

## Authoring order

1. **Weather Map** — decide where cloud masses form, which cloud types dominate, and how their
   heights vary. This is the macro shape of the sky.
2. **Low Clouds** — set the ordinary and storm layer bases independently in world metres, then tune base fade, erosion and extinction. In a legacy weather map, G selects the ordinary profile and A selects the storm profile. A mixed low-cloud map supplies the local thickness and billow strength directly.
3. **Local Cloud** — place one authored cloud map in the world for hero shapes.
4. **Middle Clouds (As / Ac)** — choose an independent layer, cloud spreading from rising towers, or both.
5. **Cirrus** — add the high ice-cloud veil, with its own coverage/type weather and lighting.
6. **Cloud Motion** — set the wind vector, internal development and disturbance. Development also advances the three-dimensional transport of moist air within convective clouds. Setting it to zero holds the current transport phase.
7. **Lighting** — tune brightness, directional/view extinction, scattering, ambient response and the
   advanced source integration.
8. **Quality & Performance** — ray range, shadow-volume range and march step size. A shorter range and
   larger steps cost less; smaller steps keep more detail at a higher cost.
9. **Vanilla Clouds** — the legacy geometry path and its relighting mixes, kept last because it is a
   separate renderer.

## Combining low and middle clouds

Select **Enable middle clouds** and set **Middle cloud base** in world metres. A species preset preserves this height, the seed, wave direction and painted map influence. Existing scenes keep their saved settings until edited.

| Desired sky                                       | Middle cloud species preset              | What to adjust                                                                                                                                                                                           |
| ------------------------------------------------- | ---------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Shallow cumulus with a separate layer above       | Altocumulus stratiformis (perlucidus)    | Leave **Cloud from rising towers** at 0. Keep the base above the shallow tops.                                                                                                                           |
| Scattered towers growing through an existing bank | Mixed middle clouds                      | Starts at 0.52 coverage and 0.58 tower contribution. Reduce coverage to open more gaps.                                                                                                                  |
| A skirt spreading from a deep tower               | Altocumulus from cumulus or storm towers | Starts at 0 coverage and 1.0 tower contribution. Place the middle base within reach of moist congestus or a cumulonimbus updraft. A shallow field or a detached ice anvil alone leaves this layer clear. |
| A wet frontal deck with broken cloud underneath   | Altostratus opacus                       | Use regional moisture and widespread ascent with a low cloud bank. The middle base descends most in wet, precipitating folds.                                                                            |

To isolate cloud spreading from towers, select **Altocumulus from cumulus or storm towers**. Set **Middle cloud coverage** and **Painted map influence** to zero. A painted map at full influence replaces both generated contributions. If no cloud forms, check the altitude profile. **Inversion height above cloud base** is relative to the low-cloud base, while **Middle cloud base** is an absolute altitude. For example, a low base of 1,750 m and an inversion 2,100 m above it put the cap near 3,850 m. A weak updraft can stop below the cap.

In **Cloud Motion**, give **Middle / Cirrus Velocity** a different horizontal velocity from **Low Cloud Velocity**. Released patches drift with the middle wind while the parent moves with the low wind. **Development Speed** controls the supply and ageing of those patches. At zero, the development clock stops but the winds can still carry each layer.

## Painted weather maps

Install each map as `Data/Textures/PhysicalSky/WeatherMaps/<name>/Weather.dds`. Open **Cloud distribution → Painted weather map** and select the folder name. Reopening the list discovers newly installed maps. Selecting the same map again reloads an edited DDS.

### Mixed low clouds

Choose **Low Clouds → Cloud species preset → Mixed low clouds** to generate sheets, cellular banks and shallow to towering cumulus together. **Weather Coverage** controls condensation. **Cloud Type Index** controls regional instability and **Cloud Type Variation** controls its spatial contrast. Cell spacing is measured in metres. **Cloud Motion → Development** advances the moisture field. The camera and low wind move the sampling window over a fixed pattern. Clear any selected painting or reduce **Painted map influence** to see the generated field. Each low-cloud preset preserves that influence.

The mixed layout and painted column maps share one density function and the ordinary cloud base. **Cumulus peak extinction** sets their common material strength. The preview displays coverage, reference depth above cloud base and billow strength. When legacy and column maps coexist, **Show low-cloud column map** switches between the two textures. A snapshot of a column map includes its wind-relative centre and span. The current scene supplies the cloud base and wind displacement on reload.

The four cumulus presets use the same procedural source, spacing and material. **Thermal moisture supply** changes the amount of moist air available at each source. At a low setting, dry air can break a small cloud into patches. With stronger supply, a low **Cloud Type Index** limits the rise and favours humilis. Raising the index gives sustained sources room to grow into mediocris and congestus. **Cloud Type Variation** varies that environment across the map. The controls act on the generated contribution. Reapplying a preset retains the seed and the painted-map influence.

For shallow cumulus, regional moisture favours groups of clouds. The cluster and eddy fields set the individual patches that condense within each group. Cell spacing is the scale of the source pattern. A rendered cloud's width also depends on the local moisture surplus, its neighbours and the height reached by the updraft. Existing generated mixed layouts now use their saved peak coverage as thermal moisture supply. The default is 1.

**Ray March Range** sets how far a view ray can reach. The generated low-cloud column map covers that distance in every horizontal direction, with extra space for the thermals feeding clouds at the far edge. The cache moves in whole groups of world-aligned texels. Camera motion does not change the moisture supplied at a location. A painted map uses the footprint and edges supplied in the DDS.

Under **Weather Map → Cloud distribution**, **Depth from widespread ascent (m)** sets the maximum thickness that regional ascent can contribute. Start with a stable, overcast field and increase the setting to thicken the deck. Local moisture determines how much of that thickness develops. Higher instability and sustained moisture can raise towers above the same bank, up to the ordinary cloud shell limit of 5,700 m. Zero Weather Coverage keeps the procedural field clear. Each layout endpoint stores its own setting. Applying the Mixed low clouds preset starts it at zero. The generated column DDS also records how far a convective crown may extend above its reference depth.

For congestus within a mixed sky, increase regional instability in a moist field. Broad, persistently fed cores develop several turrets from the same base. Applying the Cumulonimbus preset enables storms over the current layout. In a mixed procedural field, a sufficiently deep convective feeder must be present for a storm to form. Increasing widespread ascent can thicken the surrounding deck independently. As development advances, a fed tower can grow through its parent cloud, spread an upper canopy with the shear, and leave high outflow as the lower tower fades. A partially painted column map supplies a feeder estimate from its local coverage, depth and billow strength.

To capture a procedural field, select the Mixed low clouds preset and save a weather map snapshot. To import an external field, pack registered NumPy arrays with the included tool.

```powershell
python tools/bake-column-weather-map.py "Survey Clouds" --input clouds.npz --span 24000 18000 --origin 3000 -750
```

The required NPZ keys are `footprint`, `heightMeters` and `billow`. Add `ceilingMeters` to allow convective relief above the reference depth. All arrays must be finite, two-dimensional and registered on the same grid. Columns increase along world +X and rows along +Y. Footprint and billow strength range from 0 to 1. Both heights are metres above the ordinary base, up to 5,700 m.

Install the output folder under `Data/Textures/PhysicalSky/WeatherMaps/`. The adjacent `Weather.json` records the encoding, `spanMeters` and optional `originMeters` (default zero) in wind-relative world metres. Linear RGBA16F stores footprint F, F × reference depth H / 5700, and F × billow strength in RGB. Three-array imports use `column-v1` and keep H as the upper bound. Imports with a ceiling L use `column-v2` and store F × max(0, L − H) / 5700 in A. The packer clips heights to the shell. Each map has a finite extent. Bilinear sampling and weather transitions blend the weighted channels before the shader resolves local heights.

For a convective source, paint F where the rising air is supplied. H sets the reference depth there and L provides headroom for the rise. The renderer builds the shared three-dimensional body after blending the maps. A tower shoulder can extend above a shallower neighbour or into a neighbouring texel with zero supply. Zero headroom keeps the local column profile. The shape preview and cloud lighting use the same body. The detailed body is fully resolved for maps up to about 41 km across and fades into the column profile by 90 km across.

### Legacy coverage and type

Use one linear 2D RGBA texture. The runtime weather grid is 512 × 512. A tileable 512 × 512 `R16G16B16A16_FLOAT` DDS preserves signed type values and maps one source texel to one weather texel.

| Channel | Field                 | Range                                                                                                                                                                                         |
| ------- | --------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| R       | Low cloud coverage    | 0 to 1                                                                                                                                                                                        |
| G       | Low cloud type        | 0 to 1 across the original ordinary-layer profiles. Negative values extend stratus into the existing rain-deck profile down to −1                                                             |
| B       | Cumulonimbus coverage | 0 to 1                                                                                                                                                                                        |
| A       | Cumulonimbus type     | Negative values set the developing profile, with −1 the deepest. For mature cells, 0 to 0.5 selects ice only. From 0.5 to 1 the fraction of B in the updraft rises linearly from zero to one. |

Set B and A to zero for a low-cloud-only map. Export the channels as independent data values, with straight alpha and linear sampling. **Painted map influence** blends the asset into the generated weather. At 1 the DDS supplies the entire map. Select **None** to return to procedural weather.

Place an optional `Weather.json` beside the DDS. For a 37.5 km brush, use `{"spanMeters":[37500,37500]}`. The centre is the world origin, the image axes follow world +X and +Y, and low wind advects the map and material together. A full painting automatically uses its recorded extent. Mixed sources use the configured world window so changing a weight leaves procedural features in place. Paintings with the same registered span can share that span directly. Ordinary cover repeats and storms occupy the central footprint. Set `"ordinaryAddress":"finite"` for a projected local crop. A blend containing a finite ordinary map also has a finite output window.

**Save current RGBA weather map** in the low weather preview writes the final half-float grid, its registration, both layer-base heights and the wind offset at capture. Reuse the same material, layer bases and wind displacement to reproduce the cloud. The recorded wind offset is a reference for reproducing the capture. Loading the painting continues the scene wind. The ordinary cell organization and noise controls edit the generated map. The storm wavelength and noise algorithm control the fourth input.

The cumulonimbus generator chooses a moist parent and writes its shared base and flanking cumulus into RG. BA carries the upper cells and spreading anvil. In a repeating ordinary layer, RG repeats and BA occupies the central map footprint. For a painted storm, give the updraft a broad footprint in R. A high B and A over a dry patch can leave an overhang as the cloud rises away from the feeder. Place the anvil farther downwind by extending B with A near 0.5. Saved RGBA layouts can still use **Congestus tower development** to develop successive thermals over an ordinary cumulus profile.

Cloud Curvature Radius applies globally to the cloud layers and their shadows. The slider gives the physical radius in kilometres. Existing configurations with a low-cloud curvature value retain their weather-shell geometry. Configurations without a cloud radius start at the configured planet radius.

Old single-base settings supply the initial base altitude of both layers. Rendering uses native profile dimensions in metres and the registered map span. Legacy scene-wide multipliers do not rewrite authored type values.

The peak visible extinction defaults for stratus, cumulus and a convective core are 0.045, 0.105 and 0.060 m⁻¹. For spherical liquid drops much larger than visible wavelengths, β ≈ 3 LWC / (2 ρw rₑ). The three full-density reference parcels use (liquid water content in g/m³, effective radius in µm) of (0.30, 10), (0.84, 12) and (0.72, 18). Local extinction also depends on the shaped condensate field. The storm core value represents its liquid portion. The anvil has a separate, weaker extinction response that fades as the outflow thins. [Airborne stratocumulus extinction](https://doi.org/10.1029/2001JD001108) · [Aircraft measurements of stratiform and convective water content](https://doi.org/10.1175/2007JAS2522.1)

## Page layout

| Section               | Default  | Scope       | Notes                                                                |
| --------------------- | -------- | ----------- | -------------------------------------------------------------------- |
| Status header         | Always   | Mixed       | Enable toggle, readiness badge, scene note and altitude profile.     |
| Weather Map           | Open     | Scene       | Coverage/type/height parameters. Map source, noise and preview fold. |
| Low Clouds            | Open     | Scene       | Altitude & scale, shape and density sub-groups.                      |
| Local Cloud           | Closed   | Scene       | One complete local cloud state per scene.                            |
| Cirrus                | Enabled? | Scene       | Altitude, density, weather, optional local map and cirrus lighting.  |
| Cloud Motion          | Open     | Scene       | X/Y velocities, development, disturbance and a live speed readout.   |
| Cloud Lighting        | Open     | Scene       | Intensity, scattering, sky/ground light and advanced source details. |
| Quality & Performance | Closed   | Global only | Hidden while editing a scene.                                        |
| Vanilla Clouds        | Off/on\* | Mixed       | Toggle is scene-authorable; relighting mixes are global and hidden.  |

\* The vanilla section opens by default when volumetric clouds are disabled, so a vanilla-only setup
does not start with an empty page.

All sections use `ImGui::CollapsingHeader` with `ImGuiTreeNodeFlags_SpanAvailWidth`. The open/closed
state is remembered by ImGui; the first-use default only picks the initial state. Section labels go
through the translation system like every other control.

## Status header and altitude profile

- The **Enable Volumetric Clouds** toggle sits at the top with a `Ready` / `Not Ready` badge while
  the feature is on. The badge reflects the same `ShadersOK()` check the renderer uses.
- The **altitude profile** is drawn with `ImDrawList` from the live settings: a filled band for the
  low deck, a line for cirrus, and a ground line. It is not an input; it is a readout that makes the
  altitude sliders and the cirrus height legible together.
- The low-cloud band doubles as a **slab preview**. The generated cloud image is drawn directly into
  that band, between the base and top altitudes; the band fill is dimmed behind it and the low-cloud
  label gets a small chip so it stays readable over the clouds.
- In a scene page, a note states what is being edited and that global map/noise/quality settings are
  hidden. If volumetric clouds are globally off, a warning says to enable them in the feature page.

### Low-cloud slab preview

`CloudCrossSection.cs.hlsl` composites **eight parallel density slices along Y** into one 512x160
texture, which is drawn inside the altitude profile's low-cloud band:

- The preview spans the registered weather field around the camera. Each slice samples the published weather maps, the two world-space layer bases and the same moisture transport, Worley and NVDF shaping as the main view.
- Opacity shows accumulated extinction across eight slices. Local cloud instances and scene lighting are excluded.

- The visible preview refreshes when the weather, transport phase or settings change, or when the camera moves 32 m.
- `cloudCrossSectionDirty` / `cloudCrossSectionReady` gate the dispatch. If the shader or texture is
  unavailable, the altitude profile falls back to its plain altitude band.

## Scene Manager

The Scene Manager replays this same page through `SceneWidgetInterceptor`. The Cloud page therefore
keeps the Scene Manager surface automatically:

- Scene-authorable controls stay ordinary ImGui widgets, so the interceptor binds them and attaches
  its gutter. The page does not add a second authoring path.
- Global-only blocks are omitted while `SceneWidgetInterceptor::IsArmed()` is true: map source and
  noise, the weather-map preview, quality/performance and the vanilla relighting mixes.
- The vanilla on/off switch remains visible because the scene policy allows cloud switches in
  interior and non-periodic location contexts.
- The local cloud and cirrus weather states keep their own scene-override buttons, because each is a
  single aggregate `SceneBlend` value rather than a list of independent controls.
- Section headers are `CollapsingHeader` scopes, so the generated catalog records them in
  `displayPath` / `displayPathKeys`; the Scene Manager copy UI and feature list show the same names
  as the feature page.
- Wind keeps direct X/Y controls, so the catalog and baseline editor bind the same stored values
  without angle wraparound ambiguity.

See [scene-settings-framework.md](../development/scene-settings-framework.md#physical-sky) for the
policy table and the scene-apply contract.

## Implementation map

- `PhysicalSky::DrawCloudStatus` — enable toggle, readiness badge and scene notes.
- `PhysicalSky::DrawCloudLayerProfile` — the altitude diagram and the slab image drawn in its low band.
- `PhysicalSky::RenderCloudCrossSection` — the low-cloud slab dispatch.
- `CloudCrossSection.cs.hlsl` — the eight-slice extinction preview.
- `CloudBodyGenerate.cs.hlsl` reconstructs retained moist air from the published column moments and the phase of `CloudTransport.dds`. Two staggered thermal releases rise from the moisture centroid of each feeding area. Each widens as it rises and loses moisture near the end of its cycle. The overlapping releases and their common moist wake give a developing tower shoulders at different heights. This is an analytic approximation of intermittent convection. The 2 MiB runtime atlas also stores conservative column bounds. When the transport asset is unavailable, this pass uses stationary feeder phases and zero advection.
- `WeatherCloudShape.hlsli` samples the rising moist air, applies the shared saturation and turbulent mixing model, and resolves Billowy/Wispy detail near the visible interface. Weather-map snapshots include transport phase metadata for matched-phase comparisons. Regenerate the transport asset with `python tools/bake-weather-cloud-assets.py "features/Physical Sky/Textures/PhysicalSky" --transport-only`.
- `PhysicalSky::DrawWeatherMapSection` — NDF shape plus the global map-source/noise/preview folds.
- `PhysicalSky::DrawLowCloudSection` — altitude, shape and density.
- `PhysicalSky::SettingsVolumetricClouds` — local cloud, cirrus, motion, lighting, quality, in order.
- `NdfManager::DrawNdfSource` / `DrawNdfShape` / `DrawNdfOverlay` / `DrawNdfNoise` — split out of the
  former monolithic map panel so the page can place them.
- `CirrusMapManager::DrawSettings` — cirrus body, weather state and cirrus lighting.
