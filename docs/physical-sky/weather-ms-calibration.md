# Multiple scattering of sunlight in weather clouds

The production weather marcher integrates direct sunlight at the visible water, short forward scattering along the sun and view paths, and sunlight arriving from a 14-direction world-space field. The field stores energy after scattering through surrounding cloud water and carries the external visibility at its source. The weather marcher uses the same field for the main view and reflections.

The solver applies atmospheric transmittance to the incident solar RGB where the beam enters cloud water. It transports the resulting spectrum in all 14 directions between grid levels. For shading it publishes the quadrature-weighted mean RGB, mean luminance, and first harmonic of log luminance. The projection of this harmonic onto the view direction estimates attenuation on the dark side. On the bright side the angular response increases the mean by at most 75%. Bright directions can dominate the linear mean in an anisotropic field. The lookup uses the difference between the harmonic's magnitude and its projection to reduce the mean's contribution away from the main lobe by up to 27%. Isotropic light returns the stored mean. The view combines the angular luminance response with the transported chromaticity and restores the source intensity with the existing 0.815 calibration factor. Direct sunlight, short forward scattering and sky illumination retain their own source terms.

The lookup averages the reconstructed coefficients over a footprint one quarter of a cell wide on each axis. Inside a trilinear region the average equals the value at the center. Crossing a texel center gives the coefficients a continuous slope along that axis. Each crossing axis adds one interpolation coordinate, and hardware trilinear fetches evaluate only the combinations needed by the footprint.

Frames 36067, 22589 and 6283 informed calibration. Opaque regions alone miss shadow-side errors in transparent banks. The thin-cloud comparison for 36067 uses the captured solar disk radius, matched opacity and independent path-tracing batches. In order of increasing opacity, the current three thin-region production-to-reference ratios are 1.23, 1.39 and 0.94. Across the three captures, 31 of 33 opaque regions remain within 0.7–1.3. The experiments below record previous transport models and calibration data.

## Where brightness and detail come from in the offline cloud wall

The perspective reference uses the original rays, a 16 m export of cloud extinction, the recorded solar spectrum as a function of position, the directional sky radiance, and the same display curve as the original replay. The recorded lower boundary is black and the eye-to-cloud atmospheric transmittance is one. Three disjoint sets of paths reach the image: sunlight scattered once, sunlight scattered at least twice, and skylight scattered at least once. The solar split replays the same sampled first collision and checks its unit-irradiance contribution against the original batch.

| Linear luminance in 1,065 opaque rays | Sun, once | Sun, multiple | Sky, all orders |
| ------------------------------------- | --------: | ------------: | --------------: |
| Path tracing                          |     0.031 |         3.193 |           0.162 |
| Original native shading               |     0.031 |         2.477 |           0.053 |

The reference values are medians of groups of four independent batch means for each source. On a denser patch of 1,920 opaque rays, neighbouring rays separated by about 78 m at the visible water receive 97.6% of their squared luminance difference from solar multiple scattering. The original shading gives this component 1.84 times the reference RMS difference. Its signed projection onto the reference differences is 0.48, where an exact image gives one. Increasing the contrast of that component would exaggerate spatial errors. At about 19 m spacing the path-traced share remains 97%, with greater Monte Carlo uncertainty. These samples do not resolve metre-scale detail.

`assess.source_contrast(batches, prediction, mask, lag)` takes linear source luminances in `[batch, y, x, source]` order, matched prediction channels in `[y, x, source]`, and a pixel spacing. For each included ray pair let `d_i` be the signed difference for source `i` and `d` its sum across sources. Its share is `mean(d_i * d) / mean(d * d)`. Products use distinct independent batches because source estimates from a common path can have correlated noise. Shares sum to one and can be negative where a source fills a shadow. The routine also reports sensitivity to leaving out a batch and the model's per-source RMS and signed projection. The physical spacings above use the angular separation of the rays at their mean extinction-weighted interaction depth.

### Implications for a world-space approximation

- The solar beam gets its spectrum and external visibility on entry. Sunward optical depth and the droplet phase function govern single scattering at visible cloud water. The angular width of the solar disk matters near forward scattering.
- Multiple scattering transports energy from illuminated water through the cloud and across air gaps. A cloudlet can receive light originally intercepted by a different lobe. Preserve the direction of incoming radiance until the distribution is broad enough to approximate with fewer angular components. Nearly forward collisions lengthen the effective transport distance for a given amount of water.
- High-order sunlight can carry fine contrast. In the sampled wall patch roughly 64% of multiple-scattered energy came from a first solar collision over 192 m away, while 92% had a final free flight shorter than 48 m. Local water sets the last scattering probability and optical depth to the eye. A broad incident field can therefore have a detailed visible response. The useful grid spacing depends on the optical thickness across one cell, the density gradient and the angular distribution of incoming light.
- The sky and ground provide directional boundary radiance. Their relative contributions depend on what the surrounding medium transmits or scatters into the visible water. The sky supplied about 5% in this wall and the recorded ground contributed zero. The two boundaries require independent checks for cloud bases, different sun directions and different ground albedos.
- The weather map and NVDF specify where the water is. The same extinction affects beam loss, scattering and transmission to the eye. View filtering acts on the resulting signal. The camera direction selects outgoing radiance from a world-space field.

### Which spatial scales need a lighting estimate

For an eye ray with total optical depth `tau`, the scattered radiance is the integral of `exp(-t) S(t, view) dt` from zero to `tau`. If the source per unit optical depth is spatially uniform, this becomes `S * (1 - exp(-tau))`. Moving a dense boundary along an already opaque ray then has very little effect on brightness. Moving the same boundary through an incident light gradient exposes a different source and can give the lobe a visible light and dark side. For a partially transparent wisp, changes in optical depth also change the amount of background seen through it.

A controlled example uses a 384 m weather volume sampled every 3 m. The source-uniform control knows the full-resolution extinction and receives the measured mean source separately for each region and angle. At a scattering angle of 32°, its RMS brightness difference between adjacent rays is 90% of PT in the semitransparent rim and only 4% in the opaque region. At a 24 m ray spacing in the opaque region it gives 2% of PT. These results concern a finite crop. Neighbouring thick clouds can supply additional illumination in an open sky.

- At the illuminated water, direct sunlight depends on the solar disc, the incident spectrum and sunward optical depth. Deposit intercepted power at the illuminated location. The source of light reaching a deeply shaded receiver may lie in another lobe. Multiplying that contribution by the receiver's solar visibility a second time incorrectly removes it in shadow.
- Propagation between lobes needs a world-space estimate of incoming radiance and its direction. Straight paths attenuate over the extinction mean free path. The transport mean free path, `1 / (sigma_a + (1 - g) * sigma_s)`, also accounts for light continuing nearly forward after a collision. Air gaps transmit radiance. Physical extent alone does not specify a filter width.
- At a visible lobe or wisp, use local extinction for the last collision and for transmission to the eye. Resolve early angular turns where the beam or incident radiance changes across an optical depth of order one. The local spatial variation of the remaining source matters even at high scattering orders. In the 3 m rim, once-scattered sunlight accounts for 61% of the signed-difference power at 24° and 23% at 105°. The remainder comes from solar multiple scattering. In several opaque views the uncertainty of the finest difference remains large. The 12 m and 24 m differences provide more reliable constraints there.
- Upper-sky radiance and light leaving the ground enter from different directions. A ground boundary can include direct sunlight and skylight reflected from terrain, with terrain albedo and cloud shadows. A response to unit lower-hemisphere radiance measures the sensitivity to that input. It does not predict the incident ground radiance. Camera orientation selects the outgoing direction. Translation also changes eye-ray extinction and atmospheric perspective.

### Upper and lower boundary check

`tools/cloud-ms-calibration/boundary_reference.py` traces from the side, below and above through the same finite voxel volume. It conditions the first collision on the exact ray opacity and tracks four disjoint channels, upper and lower radiance scattered once or several times. Each hemisphere has uniform unit radiance when active. For conservative water illuminated equally from every direction, the sum of the scattered channels equals the ray opacity. On the 96³ congestus volume the maximum absolute error over the three images was 1.2 × 10⁻⁷.

| Finite cloud window seen from below | Upper boundary response | Lower boundary response |
| ----------------------------------- | ----------------------: | ----------------------: |
| Fractus                             |                    0.70 |                    0.05 |
| Humilis                             |                    0.78 |                    0.14 |
| Mediocris                           |                    0.28 |                    0.60 |
| Congestus                           |                    0.29 |                    0.60 |
| Stratus                             |                    0.70 |                    0.27 |
| Stratocumulus                       |                    0.73 |                    0.19 |
| Deep convection                     |                    0.43 |                    0.49 |

Each entry is the median of batch means over rays with opacity above 0.5. The same congestus viewed from the side gives 0.66 from above and 0.26 from below. These are tests of illumination and optical geometry for particular cloud windows. Species-specific lighting coefficients would discard the angular dependence.

### Independence of the reference batches

The older forward photon tracer seeded a launch using `hash(lane ^ hash(seed))`. In a launch of 2¹⁷ photons, seeds with matching upper 15 hash bits produced identical photon paths in a different order. The eight original high-sample side-light batches for the 3 m rim used 8,192 launches with 7,250 distinct path sets. Repeated rare paths can create apparent texture in estimates that subtract Monte Carlo noise using products between batches.

New forward references assign a distinct PCG32 stream to each launch and lane. The new perspective and orthographic checks independently trace paths from the camera, sampling both the camera-side and sun-side phase lobes. For forward and reciprocal traces with independent streams, the whole-cloud mean multiple-scattered sunlight in the 3 m rim agreed to 1.6% under side lighting and 0.2% at 32°. Raw individual photon samples are not clipped. All 46 finite windows used in the split-order comparison below have fresh reciprocal references. Older measurements farther down this document retain their original references.

### Offline directional transport experiment

A D3D11 replay samples the production density, measures the power lost along solar rays on the three sun-facing grid boundaries, and deposits that power in world space. Incident solar irradiance and external transmission are evaluated at each deposit. The solver transports the broad part of the water phase in 14 directions. It evaluates the convolution for two broad scattering events separately and sums repeated scattering along the same discrete direction analytically. The camera interpolates the three surrounding angular samples. A 9.216 km volume with 192 m cells supplies incoming light to two nested, manually placed 96 m and 48 m grids. The directional fields and power reduction stay on the GPU through the native trace.

Three separate RGB solves provide a colour control. A cheaper replay transports solar luminance and uses one solar chromaticity, weighted by the power actually intercepted in the volume. In the opaque wall patch its relative channel RMS differences from three solves are 0.75%, 0.05% and 2.28% for red, green and blue. This compares two approximations under one daylight spectrum. Relative to the independent colour path tracer, the cheaper replay reaches 91% of the wide region's luminance and 95% in the patch. It retains the original sky approximation. In a second replay with an external 144 m penumbra, the 435 shadowed rays receive 1.23 times the reference solar radiance (bootstrap interval 1.14–1.28).

In paired RTX 4090 measurements at the recorded 4K camera, the original cloud passes and main trace took 6.23 ms and the candidate took 7.33 ms. Reversing the order gave 5.23 ms and 6.27 ms. The candidate includes rebuilding the three fixed world grids from procedural weather, reducing intercepted solar colour, transporting directional radiance and shading the native rays. These timings cover the selected compute passes in the replay.

The unit-sun experiment on 46 finite windows with various solar angles uses 16 iterations on the smallest grid and four at each finer level. Region means are within 20% of the independent path tracer for 44 of 46 whole clouds, 40 of 43 measurable rims, 39 of 40 transition regions and 9 of 25 deep shadows. These point estimates require at least five tiles, a reference relative half-width below 15% and mean–median disagreement below 10%. Across the original wall patch, the RMS difference at 78 m spacing falls from 1.83 times reference to 0.81. Its noise-corrected error relative to the reference difference falls from 1.84 to 0.49. More angular samples alone do little in the worst grazing case. In a higher-cost spatial convergence test with 32 iterations per fine level, halving the grid spacing brings the shaded region from 1.93 to 1.38 times reference at 14 directions. Using 26 directions gives 1.94 and 1.38 on the same grids. These finite-volume measurements leave open the cost and error of covering a moving, full-sky weather field.

### Transporting the first angular turns at a finer spacing

An independent path experiment on the grazing congestus shadow held the intercepted solar power fixed. Spreading the first solar collisions across their coarse cells raised the shadow mean to 1.186 times the control. Coarsening only the medium used for the subsequent free flights gave 1.201. Applying both changes gave 1.326. Those controls use the same reduced forward scattering lobe. Improving interpolation solely on the eye ray cannot recover the lost locations.

The split solver transports the first two broad angular turns on the fine medium. It passes the remaining scattering source to coarse cells, weighted by the extinction in their children, and accounts for each order once. The coarse sweeps reconstruct a nonnegative quadratic source with its known optical-cell mean. Each nested grid receives its parent’s incoming radiance separately for the resolved orders and the remaining field.

| Region within ±20% of the fresh reciprocal PT | Previous 14-direction solve | Two fine turns | Three fine turns |
| --------------------------------------------- | --------------------------: | -------------: | ---------------: |
| Whole cloud                                   |                       44/46 |          43/46 |            43/46 |
| Deep shade                                    |                        7/26 |          22/26 |            23/26 |
| Light/shade transition                        |                       38/39 |          38/39 |            38/39 |
| Semitransparent rim                           |                       43/45 |          43/45 |            43/45 |

These counts use solar multiple-scattered radiance, finite boxes and 24 independent batches of 256 reciprocal paths per pixel. The worst qualifying shade remains 1.49 times PT with two fine turns and 1.44 with three. Across 44 qualifying images the median relative error of the signed spatial differences rises from 0.261 to 0.292 and 0.290. Improved shadow energy on this suite coexists with a small loss of spatial accuracy.

In the procedural D3D11 replay the initial 9.216 km world box has 192 m cells and its children have 96 m and 48 m cells. An additional 1.152 km tile, located at a fixed world-space cloud lobe, reuses a 48³ subset of the existing 24 m water samples and solar deposits. Against the fresh colour PT, the two-turn replay with this tile gives 0.948 times the mean luminance of the wide opaque cloud and 0.998 in the local wall. At about 78 m spacing the signed differences in the patch have 1.00 times PT amplitude and 0.94 times its signed projection. The original replay gives 1.86 and 0.50. The improved tile still produces excess amplitude at the finest measured spacing, where the reference noise is greater.

With the local tile, the replay adds 77.3 MiB of allocated textures beyond its original resource set (format payloads). Refining the entire inner cube to 96³ requires 236.8 MiB. With alternating execution order on the RTX 4090, the local tile and its parent grids add 1.29 and 1.09 ms to the selected 4K replay passes, including density, solar input, directional transport and the native view. The full inner cube adds 1.60 and 1.92 ms. The outer box and nested tiles are fixed for this comparison. Full-distance coverage, allocation while moving, environmental light from nonuniform terrain, and the remaining rim and shadow errors still require validation before enabling this solver in the renderer.

### Separating source distance from the scale of image detail

In the perspective cloud wall, two independent sets of 64 and 96 batches trace the incident spectrum from the first sunlit collision to the last collision before the camera. Each batch has 256 paths per pixel. Across 1,920 opaque rays, sunlight first scattered within 192 m of the visible collision accounts for 33.5% of total linear luminance and 94.3% of the signed differences at approximately 78 m separation (95% batch bootstrap interval 89.4–99.8%). More distant solar entry accounts for 60.5% of luminance and 3.3% of the signed differences (−2.6–8.4%). This particular sunlit wall obtained 5.3% of its brightness from the upper sky. The projection uses cross-products of distinct batches. It can exceed one when another source fills the contrast.

A separate path tag records the greatest distance of **any scattering vertex** from the visible collision. The 96-batch result assigns 27.1% of total luminance and 86.2% of the signed differences to multiple-scattering paths wholly inside 192 m. Paths with a nearby solar entry that leave this ball and return contribute another 6.2% and 10.6%. The beam on its way to the first collision still sees all intervening extinction. Filtering just the nearby solar-entry contribution with a Gaussian of two image samples (roughly 39 m standard deviation in projection) reduces the retained 78 m signed differences to 0.72 of PT (0.67–0.76). Filtering the distant contribution gives 1.03 (0.95–1.12). This diagnostic filters outgoing radiance on the image. It establishes a bandwidth requirement in the given view. It does not prescribe a universal grid spacing.

In the 384 m rim crop under 32° illumination, direct sunlight supplies 58% of the signed 6 m differences in semitransparent rays. Seen from below in the 6.35 km deep convective crop, solar entry more than 192 m away supplies 76% of the opaque solar radiance and 55% of the 132 m differences (46–63%). Both of those tests use a unit beam and vacuum boundaries. Dense stratus and stratocumulus at low sun also received substantial distant illumination, although their opaque gradient estimates at the tested sample count could not exclude zero signal. The small-scale response therefore needs the directional illumination reaching a local cloud boundary as well as the local water. A local solve can include all internal scatter orders until a path first leaves its domain. The incoming boundary radiance then includes paths returning from outside once, with no extra factor of the receiver's direct solar visibility. Sky and ground are separate incident boundaries.

The offline CLI `solar_receiver.py volume.npz result.npz --sun X Y Z --view below` writes disjoint radiance bands for solar entry, final free flight and maximum excursion. The three partitions agree in each pixel. A homogeneous slab test at zero scattering angle checks the once-scattered result against the analytic integral.

### Wide weather grid experiment

A D3D11 prototype uses overlapping, fixed-address world bricks. It measures incoming radiance separately by scatter order across each brick boundary and samples a shared directional atlas. Three fine (24 m) bricks were selected using only cloud-water intersections. In the finite PT medium, selecting from the wall's rays gave local mean luminance of 0.977 times PT and a signed 78 m projection of 0.861. Selecting the same number from all directions gave 0.689 and 0.181. An all-sky diagnostic found 1,080 distinct finest brick addresses in only 2,661 cloudy directions. Under the complete captured weather an extended root provided nonzero transported sunlight at 27 sampled cloud locations between 32 km and 63.55 km. This last check establishes coverage. The high-resolution PT reference covers its own finite box.

Projecting the solar samples on a world-fixed plane and scrolling the root in two cells kept the coarse high-order grid aligned. At 2,661 fixed receivers a 2 m camera move across one such handoff changed the sum of absolute source differences by 0.148% of summed source, including 0.448% for the 91 distant receivers. Rebuilding the 13-brick configuration added 4.25–4.36 ms in quality and 4.49–4.50 ms in performance on the 4K RTX 4090 replay. It allocated 143.5 MiB beyond the original resources. The poor fallback away from the selected bricks and the rebuild cost preclude using this allocation as the full-sky solution.

### Matching the allocation domain across cloud sizes and camera angles

The 960 × 540 perspective comparisons use the same procedural scene, camera rays, recorded solar and sky spectra, black lower boundary, background and exposure on both sides. PT integrates a finite extinction export at 6, 10, 20 or 16 m spacing for fractus, mediocris, deep convection and the front-lit wall respectively. The first gallery collected refinement requests over the sphere inside each finite weather crop. In the full-sky comparison both allocators get requests from the complete procedural weather out to 32 km. The two renderers then solve the same finite medium. This isolates the cost in local image quality of spending resolution elsewhere in the sky.

The five-brick experiment includes the root in its budget. Each remaining brick maximizes the decrease in mean log cell width at the sampled water intersections. Each receiver contributes to at most eight candidates per level. The candidates occupy fixed world addresses. In the outer six cells of a brick its contribution fades smoothly to its parent. Within a level the available sources are normalized by their summed weights. The product of their uncovered fractions determines the weight still supplied by the parent. This lets a single isolated brick use its whole solved interior. The offline selector and the D3D11 sampling code are in `tools/cloud-ms-calibration/receiver_bricks.py` and `receiver_bricks.hlsli`.

A second experiment resolves some of the solar beam driving a second broad scatter. For a chord of reduced optical thickness `t`, the chance of a preceding local interaction averaged over the chord is `p = 1 - (1 - exp(-t)) / t`. A small atlas stores `p` and `p` times the deposited beam per unit extinction. The view adds the difference between the native and stored beams, times this interaction probability, to the pair source before applying its angular phase. This approximates the short flight from the preceding scatter. The more distant incident field remains directional.

| Linear cloud luminance / PT         | Three 24 m leaves and all ancestors | Same grids, wider sampling support | Five grids | Five grids with local beam correction |
| ----------------------------------- | ----------------------------------: | ---------------------------------: | ---------: | ------------------------------------: |
| Fractus, side                       |                               0.612 |                              0.800 |      0.757 |                                 0.765 |
| Mediocris, towers and base          |                               0.638 |                              0.809 |      0.756 |                                 0.769 |
| Deep convection, oblique from below |                               0.804 |                              0.881 |      0.887 |                                 0.894 |
| Front-lit wall                      |                               0.704 |                              0.719 |      0.709 |                                 0.729 |

The denominator is the median of independent raw PT batch means over rays where both renderers give opacity above 0.5. Display denoising only affects the left-hand PNGs. We also compared signed horizontal and vertical differences between 4 × 4 tile means, at separations of 4, 16 and 64 native pixels. Reference difference power uses products between distinct PT batches. At 16 pixels the projection of the five-grid corrected solution onto the reference differences is 0.45, 0.42, 0.57 and 0.20 respectively. The earlier full-sky allocation gave 0.26, 0.15, 0.35 and 0.15. A perfect spatial match gives one. The front-lit wall still loses much of the lobe relief. In the oblique storm the five-grid solution retains a warmer shaded face and excess sunlight along the base. The mean of a dark base patch reaches 1.73 times PT even though the whole cloud is underlit.

Independent source tagging at one sample every eight pixels explains part of this behaviour. In the left mediocris tower in the first gallery the native direct sun matched PT, solar multiple scattering was 0.34 times PT, and skylight was 0.42 times PT. Solar multiple scattering accounted for 91% of the missing luminance there. In the deep base patch of that gallery the same source reached 2.48 times PT and the sky reached 0.96 times PT.

Three additional perspectives of the same mediocris weather were traced after choosing the five-grid and local beam rules. Looking down onto the crown gives 0.82 times PT. One camera facing the sun sees the cut face of the reference box. About 55% of its matched rays have their median water collision within 100 m of an export face. This stress case gives 1.48 times PT at every eighth pixel with 2,048 paths each, and 1.52 times PT in the independent full-resolution image at 256 paths per pixel. In the sparse measurement the solar multiple scattering alone reaches 2.24 times PT while scattered sky radiance is 0.58 times PT. A diagnostic with a 128 m root and eight overlapping 64 m grids spanning the complete finite cloud gives 0.95 from above, 1.30 on the cut face and 0.92 in the original tower view on the same sparse rays. Its angular solver is identical.

The other forward camera was selected using water density alone to show a natural illuminated rim. Every matched ray's median collision is at least 1.16 km from an export face. The full-resolution brightness ratio is 1.05. Independent source-tagged paths give 1.08 for single sunlight, 1.00 for multiple sunlight and 0.39 for scattered skylight. In pixels with opacity above 0.99, the signed 16-pixel projection is 0.93 over the whole view and 0.52 when both samples are more than 20 degrees from the sun. The latter ranges from 0.50 to 0.56 when omitting each batch in turn. The prominent silver edge and the dimmer water behind it therefore warrant separate measurements. In the darkest interior patches the independent-batch estimate of reference difference power at this scale is below zero, so the measured PT precision cannot resolve a contrast ratio there.

In two alternating-order 4K RTX 4090 replay runs, rebuilding the five grids and local beam atlas increased total pass time by 1.55–1.75 ms in performance mode and 1.65–1.90 ms in quality mode. Including 8,192 full-sky receiver rays bounded by the weather shell gives 3.41–3.63 ms and 3.57–3.73 ms respectively. CPU selection and readback are additional costs. Bounding the scout to the two weather intervals reproduced all 32,768 original receiver records over the four gallery skies bit for bit. The CPU selector took about 27 ms in NumPy on the open wall sky with 2,654 hit directions. In a separate test of the five-grid directional source at 2,661 fixed world points, a 120 m camera move changed summed absolute radiance by 0.017% of the sum and a 2 m crossing of a root handoff changed it by 0.121%. The fine brick addresses were unchanged across each of these two pairs. These measurements leave brick replacement, sustained frame cost, bright-angle bias and local surface contrast open.

#### Replaying the five grids with the worktree environment

The following two tables used an empty initial environmental mip. The replay omitted the seed and expansion issued by the game. The directional-sky section below gives corrected total radiances. The solar-only comparisons and path classifications are reproducible independently of that initialization.

The five-grid images above used the gallery's saved scalar sky occlusion. A second D3D11 replay paired the same solar solver with the worktree's three pairs of sky/ground chords, two-stream response and weather sky source. All four cameras reproduced their earlier RGBA16F transmittance exactly. Subtracting an independent sky-only render from each full image changed the recovered solar radiance by less than 0.04% in summed absolute RGB relative to total solar RGB. Both displays use the same exposure and background. The 960 × 540 PT estimates use 1,024, 512, 512 and 256 samples per pixel in table order.

| View                       | Previous total / PT | Two-stream total / PT | Two-stream sky alone / sky PT |
| -------------------------- | ------------------: | --------------------: | ----------------------------: |
| Fractus from the side      |               0.765 |                 0.634 |                         0.441 |
| Mediocris towers           |               0.769 |                 0.757 |                         0.348 |
| Deep convection from below |               0.894 |                 0.895 |                         0.337 |
| Natural sunward edge       |               1.054 |                 1.053 |                         0.345 |

The sky column uses independently source-tagged PT at every eighth pixel. Both images must have opacity above 0.5. The deep-base patch reaches 1.71 times PT across 14,313 image pixels and 1.72 on its every-eighth-pixel subset. On the 180 source-tagged rays in that patch the combined solar contribution reaches 2.16 times its reference while skylight reaches 0.93. The bright sunward rim also conceals lost variation across the flank. On opaque rays looking more than 20° away from the sun, the predicted signed 16-pixel differences project onto the PT differences with a coefficient of 0.53. Replacing the environment alone leaves both spatial discrepancies. The reference water grid spacing is 6–20 m across these views.

### High-order transport at a weather-cloud receiver

The camera-side PT tags the sampled HG or Draine component at each continuation. At a connection to the solar disc the posterior Draine weight is the broad part of the phase divided by the complete mixture PDF. Both terminal events of the two-event proposal receive their conditional weights. The MIS weights use the complete phase. Adding the five solar images (single, then multiple with 0–1, 2, 3–4 or at least 5 broad events) reproduced the earlier solar image to below one part per million in summed absolute luminance. The orthographic reference exposes the same four multiple-scattering bands in `solar_receiver.py`.

For the oblique deep base patch, 98.6% of solar radiance came through at least five broad events. For the left mediocris tower it was 84.7%, for the cloudy fractus pixels 18.0%, and for the natural sunward view 8.5%. The first two early families together were within 2% of their corresponding references in the left tower. Later scattering provided too little solar radiance there and too much at the storm base.

In the previous solver the coarser grid's complete source was interpolated back to a fine cell. It included the coarser estimate of a scattering order already known on that fine grid. The revised solver restricts the known injection to the coarse water, solves for the excess over that injection, then adds the excess to the fine injection. One directional flight and scatter on the fine water grid resolve the last interaction. Parent grids first perform eight iterations at 12³ to supply boundary light to their children. Each 24³ solve uses four iterations with bounded residual extrapolation on every second iteration. The 48³ directional sweep samples the coarse excess in its original buffer and uses one additional fine flight buffer. This change operates in world space during the shared update. The offline shader is `tools/cloud-ms-calibration/late_transport.cs.hlsl`.

An independent underside camera was chosen using extinction alone. The median horizontal distance from the first representative water collision to the side of the export was 3.47 km. Only 0.13% of the matched cloudy rays lay within 200 m of a side. Its full-frame reference comprises ten equal-weight, independent 128-sample estimates, 1,280 paths per pixel in total. Reconstructing the display with two additional spatial bands lowered held-out luminance error in both halves of the dark central region. All numbers below use the unfiltered estimates. Variation across batches still prevents a stable signed 16-pixel contrast estimate in that central region.

| Linear luminance / PT                      | Previous five grids | Revised, receiver-selected | Revised, camera-centred | Signed 16-pixel projection, previous → selected |
| ------------------------------------------ | ------------------: | -------------------------: | ----------------------: | ----------------------------------------------: |
| Fractus, side                              |               0.634 |                      0.642 |                   0.652 |                                     0.41 → 0.43 |
| Mediocris, towers                          |               0.757 |                      0.771 |                   0.771 |                                     0.42 → 0.49 |
| Deep storm, oblique                        |               0.895 |                      0.857 |                   0.814 |                                     0.57 → 0.58 |
| Front-lit wall                             |               0.729 |                      0.764 |                   0.737 |                                     0.20 → 0.26 |
| Natural sunward edge                       |               1.053 |                      1.057 |                   1.031 |                                     1.06 → 1.06 |
| Natural underside                          |               1.318 |                      1.052 |                   1.003 |                                     0.27 → 0.35 |
| Natural underside, central dark face       |               2.277 |                      1.639 |                   1.393 |                                      unresolved |
| Natural underside, lower-right bright edge |               0.780 |                      0.734 |                   0.744 |                                     0.28 → 0.36 |
| Oblique storm, dark base patch             |               1.713 |                      1.419 |                   1.763 |                                     0.57 → 0.58 |

Two controls separate incomplete iteration from limited world-space resolution. Repeating up to 48 coarse iterations per selected grid gave 0.995 over the natural underside, 1.408 in its centre and 0.760 at its bright edge. A more expensive 12-grid solve covered the finite storm at 128 m and refined the water-selected central receiver down to 16 m. With 48 iterations it gave 0.947, 1.230 and 0.832 in the same three regions. The central sky component on the independently tagged rays was already 93% of PT. Convergence and resolution of transported sunlight both affect the dark underside. The full-frame brightness can conceal errors of opposite signs within it.

At 4K on the RTX 4090, keeping receiver selection and replacing only the shared solver added 0.13–0.19 ms to the shared GPU pass across the two reconstruction modes and reversed measurement order. A second implementation places five nested grids directly from the camera position, weather altitude bounds and trace range. Cell spacings at 32 km are 1,536, 384, 128, 64 and 32 m. It avoids 8,192 receiver rays and the CPU readback. Against the earlier five-grid prototype including those rays, the revised fixed layout saved 1.64–1.67 ms of measured total GPU time in performance mode and 1.48–1.60 ms in quality mode. These are differences between offline full-rebuild replays. CPU readback time is excluded. At 2,661 fixed water points, a 120 m camera move changed the summed absolute later-order source by 0.056% of its sum. A 2 m move across a root scroll changed it by 0.514%, with one sample changing by over 20%. The continuous motion sequence and the visible consequence of that isolated change have not been validated. Both layouts remain experimental.

### Directional sky at the last cloud collision

The game seeds both light-volume mips and expands them before updating individual slices. The corrected D3D11 replay does the same three dispatches, then advances the ambient update counter once per slice. After 184 updates, the mean upper-plus-lower unit response in matched fractus pixels changed from 0.50 to 0.87. The independent reference gave 0.87. Subtracting a separate sky photograph from the full color photograph preserved the six solar images to RGBA16F rounding. Native transmittance remained bit-identical.

The reference tagged the escape direction and number of broad Draine events for every surviving path. Reassembling the bins recovered the original sky RGB within one part per million in relative L1 in each of 48 independent batches. On the natural storm underside, 98% of sky radiance in the central dark face passed through five or more broad scatters. In the same view's thin pixels, 69% arrived without a broad scatter. In the matched fractus body pixels, 91% arrived through one to four broad scatters and 66% entered within 14.5 degrees of the horizon.

For native water depth `t`, albedo `a` and narrow-lobe weight `f`, the reduced depth is `t' = (1 - a f) t`. Paths with one or more forward events and zero broad events contribute `(exp(-t') - exp(-t)) L_boundary(view)` in the delta approximation. Eight directional sweeps solve the incident light inside a fixed water volume. Each hemisphere stores its mean residual incident RGB and mean unscattered transmission in one RGBA16F texture. The native marcher integrates this broad source with reduced extinction and albedo. Two trilinear reads at a receiver combine with per-ray integrals of the broad phase and of phase times boundary radiance. Removing the unscattered incident beam before packing prevents counting it twice. The calibration code is in `tools/cloud-ms-calibration/sky_boundary.py` and `sky_transport.hlsli`.

The native comparison uses a 64³ field computed offline from exported water, the five-grid solar light, and the same native view rays and jitter as the seeded control. Each column is a linear luminance ratio to PT. Total radiance uses every matched pixel at 960 × 540. Isolated sky uses eight independent batches sampled at every eighth pixel. Measurements use unfiltered batch means and their median.

| Receiver                             | Seeded total | Directional total | Seeded sky | Directional sky |
| ------------------------------------ | -----------: | ----------------: | ---------: | --------------: |
| Fractus body                         |         0.72 |              0.84 |       0.74 |            1.16 |
| Mediocris body                       |         0.79 |              0.85 |       0.59 |            1.32 |
| Natural sunward view, body           |         1.06 |              1.07 |       0.61 |            1.18 |
| Front-lit wall, body                 |         0.77 |              0.81 |       0.54 |            1.27 |
| Oblique storm, thin rays             |         0.52 |              0.91 |       0.20 |            0.97 |
| Oblique storm, dark base             |         1.65 |              1.81 |       1.69 |            2.23 |
| Natural underside, body              |         1.24 |              1.30 |       1.00 |            1.15 |
| Natural underside, thin rays         |         0.28 |              0.90 |       0.15 |            0.88 |
| Natural underside, lower-right edge  |         0.79 |              0.96 |       0.52 |            1.17 |
| Natural underside, central dark face |         1.99 |              1.79 |       4.07 |            2.26 |

At 16-pixel separation, the receiver reproduced about 0.60 of the signed PT luminance variation in fractus and 0.50 in mediocris. Both tower crowns remained underlit. Independent upper/lower unit-radiance tests exercised eight volumes, three views and both illuminated hemispheres. All 48 body measurements lay between 0.92 and 1.17 times PT. Only 33 of 48 thin-rim measurements met ±20%. The largest relative error was 2.02 on the weak lower-boundary contribution to a congestus rim seen from below. In the conservative white-furnace control the maximum absolute discrepancy from opacity was below 0.000003.

The current shader's isolated central sky under the storm measured 4.07, 2.92, 2.41 and 2.06 times PT after 184, 368, 736 and 1,472 updates. With the camera and view samples fixed, giving initial updates greater weight shortened the drift but amplified the change when a slice was replaced. The production history retains its existing behavior.

With the volumes held fixed, 48 alternating D3D11 GPU timestamp samples per variant on the RTX 4090 measured the normal 4×4 view entry. On fractus the receiver added 0.083 ms in performance and 0.216 ms in quality. Under the storm it added 0.116 and 0.232 ms. These figures cover the view only. The directional cache was constructed offline. Its update cost and moving-world handoff remain unverified.

On the independent source grid, substituting exact PT sky still leaves the central underside at 1.75 times total PT and the left mediocris tower at 0.76. The opposite solar residuals and the cloud-base regression above keep this receiver experimental. A common solar transport correction can address both regions while preserving the sky contribution that improved thin edges. Full-size photographs and regional reports are under `build/cloud-world-transport/gallery/seeded-review`.

### Compact solar radiance at the receiver

The same six cameras were photographed with fixed native water, sky, exposure and 14-direction solar sweeps. The new writer projects the final angular scatter matrix once per material. Per cell it accumulates the mean high-order radiance `J` and its first angular moment `F` in view-ray coordinates. It stores these four values in RGBA16F. A second RGBA16F texel carries the mean amplitude of the two-broad-event term and the two coefficients of the local beam correction. Its phase factor still comes from the analytic angular lookup. The earlier direct and narrow paths retain their existing sunward and camera columns.

The receiver interpolates the linear moments, sets `g = F/J` and reconstructs angular radiance along unit view direction `v` as `J (1 − |g|²) / |v − g|³`. This normalized Henyey–Greenstein distribution integrates to mean `J` and first moment `F`. A single lobe cannot represent two distinct angular peaks. The finite angular bin size bounds `|g|` at 14/15 for this quadrature, including half-float edge cases. An independently integrated D3D11 sphere test used 65,536 directions per case, including vacuum, very weak radiance and the limiting lobe. Its maximum normalized absolute discrepancy in the mean or flux components was below 0.000001. The source is in `tools/cloud-ms-calibration/solar_moments.cs.hlsl`, `solar_moments.hlsli` and `solar_moments.py`.

The two output atlases occupy 8.44 MiB for five 48³ grids, down from 31.64 MiB. Each participating grid takes two trilinear reads in the view, down from four. Fusing the last scatter, angular projection and atlas write removes two dispatches per grid. The iterative solver still needs its angular scratch textures. A control reconstructed radiance from a bounded linear function of view direction using the same storage. In the selected-grid oblique storm, that control gave 1.99 times PT on the dark base, versus 1.72 for the normalized lobe.

| View or region                             | Original 14 channels, selected grids | Compact, selected grids | Compact, fixed grids |
| ------------------------------------------ | -----------------------------------: | ----------------------: | -------------------: |
| Fractus, side                              |                                 0.84 |                    0.84 |                 0.85 |
| Mediocris, body                            |                                 0.85 |                    0.85 |                 0.84 |
| Mediocris, left tower                      |                                 0.78 |                    0.81 |                 0.71 |
| Mediocris, right crown                     |                                 0.77 |                    0.90 |                 0.87 |
| Natural sunward rim view, body             |                                 1.07 |                    1.06 |                 1.03 |
| Front-lit wall, body                       |                                 0.81 |                    0.82 |                 0.79 |
| Oblique storm, body                        |                                 0.94 |                    1.03 |                 0.96 |
| Oblique storm, base patch                  |                                 1.81 |                    1.72 |                 2.01 |
| Natural underside, body                    |                                 1.30 |                    1.14 |                 1.09 |
| Natural underside, central dark face       |                                 1.79 |                    1.57 |                 1.36 |
| Natural underside, lower-right bright edge |                                 0.96 |                    0.83 |                 0.82 |

Values are ratios of linear luminance to the median of independent raw PT batch means. Both full-resolution images must agree on opacity above 0.5 for the body comparison. The compact selected grids gave signed PT contrast projections at 4, 16 and 64 pixel separations of 0.56, 0.63 and 0.78 for the oblique storm and 0.28, 0.27 and 0.37 for the front-lit wall. The natural sunward view reached 1.06 at 16 pixels, falling to 0.51 on opaque rays more than 20° off the solar axis. The bright rim, the shaded flank and the detailed sunlit wall warrant different readings of the same image. The gallery includes unfiltered PT beside the presentation-denoised version at two exposures. PT water spacing is 6–20 m.

A separate intervention changed the medium supplied to the solar sweeps. Each destination cell received the volume-overlap integral of the PT extinction, counting vacuum outside the export. The root mass agreed within 0.001% before half storage. The original irradiance was retained in originally wet cells. Newly wet cells used the captured solar spectrum at the cell centre. The copy control reproduced the original images bit for bit, and independent GPU readback verified all 30 reference water grids. Using the exact mean water on the same coarse transport grid raised the left tower from 0.78 to 0.82 and the natural central underside from 1.79 to 2.23. This rules out simply improving the extinction average as a general solution. Mean extinction alone does not retain the distribution of transmittance through a partly cloudy cell.

Two alternating-order runs on an RTX 4090 used 32 paired GPU timestamps per run and the native 4K 4×4 trace in each quality mode. With the selected layout, the full solar rebuild took 1.38–1.60 ms in fractus and 1.64–1.77 ms under the storm. The 8,192-ray full-sky search took another 0.89–1.13 ms. The timed sequence includes the search, solar solve and main trace with the directional sky already populated. Under the storm it took 4.99–5.09 ms in performance mode and 7.82–8.11 ms in quality mode. Relative to the 14-channel selected control this saved 0.19 ms in both performance runs and 0.35–0.61 ms in quality. Fractus performance varied from a 0.13 ms saving to a 0.51 ms increase. The fixed-grid compact model took 3.90–3.99 ms and 7.01–7.12 ms under the storm. CPU selection/readback, sky construction, temporal reprojection and composition are outside these intervals.

At 2,661 fixed water points in the open weather field, the outgoing direction remained fixed while the camera moved. A 120 m move changed the later-order source by 0.032% in relative L1 with selected grids and 0.056% with fixed grids. Across a 2 m root-grid scroll the changes were 0.213% and 0.516%. One point in each layout changed by more than 20% in the latter test. This measures world-space lighting at two transitions. Screen-space temporal behavior during continuous camera motion still needs a separate test.

The compact representation is the retained offline candidate. The cloud-selected layout preserves more of the oblique storm and tower relief than the fixed layout. The latter avoids GPU receiver search and CPU readback. The directional sky cache is still populated offline. Full-size images and per-region measurements are under `build/cloud-world-transport/gallery/solar-review`. Each view's `solar-verified` directory contains the D3D11 replay and shader constants.

### Allocating the same five solar grids from cached extinction

The offline D3D11 candidate reuses mip zero of the native 224 × 224 × 32 weather-light texture. Its green channel stores extinction per metre. A 64 × 32 equal-solid-angle quadrature follows the weather shell out to the configured trace range. Each ray supplies the probability of encountering water and the conditional mean position of the first collision. Within each marching interval the mean follows the truncated exponential distribution. The observer can turn without rotating the quadrature. Placement uses neither the sun direction nor the camera's field of view.

The first child centres on the opacity-weighted mean of the observations. Successive children use a Gaussian about the preceding continuous estimate, with radius equal to the new child's half-width. The published grid corners snap to two-cell increments inside their parent. Clear sky uses the nominal camera clipmaps. At 32 km the cell widths are 1,536, 384, 128, 64 and 32 m. The cloud shape, source functions and sky reconstruction are shared across all layout comparisons.

`receiver_observations.cs.hlsl` reads the existing extinction. `receiver_layout.cs.hlsl` writes the layout and coordinate transforms into one 3,840-byte buffer. A D3D11.1 GPU copy and constant-buffer range bindings supply the same layout to water, beam, parent boundaries and receiver. Normal dispatch has no readback. The offline replay requires constant-buffer offset support. The Python reference `observed_clipmaps` in `receiver_bricks.py` was checked on the GPU for clear sky, a single hit, separated banks, unequal opacity, reordered observations and containment at the root edge. Both immediate and deferred context paths reproduced the test photographs in fractus and under the storm.

| Full-resolution linear luminance / PT | Fixed compact grids | Previous CPU selection | Cached extinction |
| ------------------------------------- | ------------------: | ---------------------: | ----------------: |
| Fractus body                          |                0.85 |                   0.84 |              1.01 |
| Mediocris body                        |                0.84 |                   0.85 |              0.95 |
| Mediocris left tower                  |                0.71 |                   0.81 |              0.73 |
| Mediocris right crown                 |                0.87 |                   0.90 |              1.16 |
| Front-lit wall                        |                0.79 |                   0.82 |              0.89 |
| Natural sunward view                  |                1.03 |                   1.06 |              1.03 |
| Oblique deep convection               |                0.96 |                   1.03 |              1.02 |
| Oblique dark band                     |                2.01 |                   1.72 |              1.46 |
| Natural underside                     |                1.09 |                   1.14 |              1.07 |
| Central underside                     |                1.36 |                   1.57 |              1.30 |

Independent raw PT batch means supply the luminance reference. Noise-corrected signed contrast at 16 px in fractus, mediocris, oblique convection and the front-lit wall is 0.79, 0.63, 0.71 and 0.56 respectively. One denotes the PT amplitude projected in the correct spatial direction. The photographed reference has water voxels of 6–20 m and a presentation denoiser. It cannot resolve metre-scale edge structure. In the source-tagged dark-band rays, skylight is 32% of PT luminance. Predicted sky reaches 2.23 times PT and sunlight reaches 1.17. Skylight accounts for about 77% of the excess on that subset. In the left tower the predicted solar contribution is only 0.68 times PT. The tower and band require different diagnoses.

A control directly evaluated the cloud-shape function along 512 directions and used unweighted representative collisions. It reached 1.49 on the oblique dark band and 0.78 on the front-lit wall. Two shorter hierarchies used fourfold and eightfold spacing jumps with four and three grids respectively. They raised the central underside to 2.22 and 2.86 times PT in that control. These comparisons support retaining five levels for this implementation.

On an RTX 4090, two alternating-order runs in each mode used 32 frame pairs per run with the native 4K 4×4 trace. The cached search and layout together took 0.068–0.072 ms. Direct evaluation of cloud shape took 0.80–1.06 ms with 512 directions. The cached search, complete solar rebuild and main trace together took 2.94–3.09 ms in fractus performance, 4.59–4.64 ms in fractus quality, 4.39–4.45 ms in underside performance and 7.40–7.60 ms in underside quality. The native extinction cache and directional sky were prepopulated. Their construction, temporal reconstruction and composition are outside the timings.

With fixed world receivers and outgoing directions, a 120 m observer move changed the later-order solar source by 0.56% in relative L1. At 34 of 2,661 points the change exceeded 20%. A separate trajectory advanced the observer in 5 m increments over 120 m and in 2 m increments around a root-grid crossing. The largest observed step was at 95–100 m, where the 128 m grid scrolled. Relative L1 changed by 0.39% and 22 points changed by over 20%. Across the 2 m root scroll one point exceeded 20%. These tests identify a remaining discontinuity in world-space lighting before screen-space reconstruction.

The retained still-image candidate uses cached extinction with 2,048 directions. The six-camera gallery, two exposures, raw PT, D3D11 replay inputs and timestamp samples are under `build/cloud-world-transport/gallery/receiver-chain` and the per-camera `cache-obs-64` directories. The measured cost and image improvements justify this allocation for the offline solver. Local scrolling discontinuities and the offline construction of the directional sky remain open for runtime integration.

### Transporting skylight across the world grids

The offline D3D11 replay projects the atmospheric boundary radiance onto eight octants. In each world grid it sweeps radiance along the eight diagonals and scatters the incident field between sweeps. The child receives both scattered light and the remaining unscattered boundary illumination at its entry face. The final broad collision uses a phase-weighted table for fourteen outgoing directions. The view interpolates its enclosing three directions and integrates the result against the local weather extinction. The forward component retains the incident sky colour along the viewing direction. The photographic reference uses a black lower boundary.

The solar volume provides optical thickness over 96³ fine cells per domain. Summing each 4³ block and dividing by 4² and the solar reduction factor gives native optical depth across one of the 24³ sky cells in these unit-extinction replays. The solar grid moves by two of its 48 transport cells, exactly one sky cell. All five domains reuse four angular work textures for the current source, next source, flight and parent observation. Including the view atlas and sky projection, the replay allocates 10.88 MiB for skylight. The 32³ comparison used an additional 16³ solver at each level and 28.46 MiB.

With four scattering iterations, resetting every domain to unobstructed sky produced 2.33 times the PT total radiance in the central underside. Passing the parent field into the child reduced it to 1.28 with the same water, camera, spatial resolution and iteration count. Isolated skylight there fell from 11.67 to 2.07 times PT. Sixteen iterations reached 1.49 times PT for skylight and 1.21 for total radiance. The left mediocris tower stayed at about 0.72 of PT total at both iteration counts. Its solar contribution is about 0.68 of PT and supplies most of the reference energy in that selection.

The four-iteration photographs give whole-cloud luminance ratios of 0.94 for fractus, 0.94 for mediocris, 1.03 toward the sun, 0.89 on the front-lit wall, 1.00 in oblique deep convection and 1.09 directly under the storm. The noise-corrected signed contrast projection at 16 image pixels is 0.75, 0.63, 1.06, 0.56, 0.71 and 0.32 respectively. The body of the sunward cloud averages 1.08 times PT within five degrees of the sun and 0.74 beyond twenty degrees on opaque rays. Region scores use the median of independent raw PT batch means. Display denoising reduces noise in the published images. The geometry has 6–20 m voxels and a finite export window.

In a separate unrestricted-weather check, moving the observer by 30.72 km placed weather near the 32 km trace limit. At exactly 32 km the tested rings contained 91 wet samples in deep convection and one in fractus. Every sample received nonzero sky radiance. The nearest root face lay 36.42 km and 35.71 km from the respective observers. This tests sky-field coverage. Image reconstruction, terrain depth and range termination have separate code paths.

At the four tested scrolls, the sky was queried at 2,661 fixed water positions with fixed outgoing directions. During the 2 m root transition the 24³ grid's relative L1 change was 0.0013%, compared with 0.62% using 32³. During the 5 m transition of the fourth grid one receiver changed by 22.7%. The experiment isolates skylight from the solar solver and temporal reconstruction. The 960 × 540 native-pixel comparisons, original PT, per-region scores and GPU timings are under `build/cloud-world-transport/gallery/sky-domain-review` and `gallery/octant-sky`. The dispatch schedule is in `tools/cloud-ms-calibration/sky_clipmaps.py`.

On an RTX 4090 the incremental cost of rebuilding the four-iteration sky was 0.356–0.424 ms across two opposite ordering runs in each of two 4K cameras and two view modes. Each comparison used 32 interleaved frame pairs with the same solar update and the same receiver shader. The control reused the stored sky field. These timings include the atmosphere projection and sky propagation. The 32³ dual-resolution update measured 0.514–0.578 ms. At 24³, eight iterations cost 0.58–0.62 ms in the performance-mode fractus and quality-mode underside checks. They brought the central underside from 1.28 to 1.24 of total PT luminance and from 2.07 to 1.71 of isolated skylight. The four-iteration schedule is the offline cost/quality selection. Each of the six photographs and its isolated sky channel matched byte for byte after reusing the final flight buffer for the parent boundary.

### Budget at 4K with the four-pixel trace

The D3D11 budget replay measures the solar and sky updates, sampling distribution, 4 × 4 trace, native performance-mode Reproject, and one-pixel cloud filter. The two reconstruction histories alternate by frame as in the game. On an RTX 4090, rebuilding both world light fields every frame gave 3.75–3.91 ms for fractus and 5.02–5.25 ms directly under deep convection. Holding the already built light field gave 1.20–1.21 ms and about 2.42 ms, respectively. The saved tests use a fixed sun and water field.

The ray marcher now has an offline variant that looks up the shared sun column before evaluating its two local density probes. Those probes can only add optical depth. When every solar disc tap already has reduced optical depth of at least 16 from the shared column, the unfiltered beam is bounded by exp(−16). The code omits the direct beam and early scattering at that sample and still evaluates transported sunlight and skylight. The cutoff applies to the offline separated-order source. The production fitted source uses a different dependence on the local column. The full local probes improve reverse-lit edges. A control with one probe everywhere changed linear radiance by about 21% in the sunward camera.

With the cutoff, the trace under deep convection fell from about 1.75 ms to 1.21 ms. The six replay comparisons preserve bitwise transmission and depth. Their relative linear radiance L1 differences are below 9 × 10⁻⁹. Most differences stem from moving the nested-grid arithmetic outside the generic same-resolution brick blend and sharing incident solar colour between its two consumers. A separate attempt to reuse the current CDF interval reproduced the output exactly and saved up to about 0.03 ms in these tests.

The staged world update evaluates the existing graph in 24 ordered parts and renders from the previously published atlas until the next version is complete. Work textures are shared between updates. A second set of published textures adds 15.89 MiB. With fixed water, fixed solar parameters and a 0.8° yaw cycle, the staged and monolithic graph outputs agree in the full-resolution snapshots. The six scene medians across two opposite ordering runs are below. The per-frame light refresh averages about 0.09–0.15 ms. Individual timings vary with the GPU run.

| Offline scene                  | Median frame time, including staged world lighting (ms) |
| ------------------------------ | ------------------------------------------------------: |
| Fractus                        |                                               1.28–1.29 |
| Mediocris                      |                                               1.70–1.72 |
| Front-lit wall                 |                                               1.59–1.60 |
| Natural sunward cloud edge     |                                                    1.63 |
| Oblique deep convection        |                                               1.48–1.49 |
| Directly below deep convection |                                               1.76–1.77 |

The production shadow volume, projected mean shadow and atmospheric shadow integration add about 0.33 ms for fractus and 0.37–0.39 ms under deep convection in separate matched runs. Their outputs also agree bit for bit when reused across the fixed-weather yaw sequence. With cached shadows and staged directional transport in the same replay, the total was 1.29–1.31 ms for fractus and 1.71–1.79 ms under deep convection. This property supports an independent shadow cache keyed by the world footprint, cloud state and sun. Camera rotation alone can reuse the cache. Translation that changes the footprint, wind, weather transitions and moving light require their own update and publication tests.

The timings above exclude cubemap updates, game scheduling and additional visible cloud layers. Later replays include native 64 × 64 cloud reflection and reprojection. Slicing the exact shadow build over eight frames gave 1.93–1.96 ms under deep convection and 1.41–1.42 ms with fractus, including directional world-light updates. The outputs match a monolithic build from the same shadow inputs. Against a live rebuild, with the eye fixed and only 0.5 m of wind displacement, the old deep-convection shadow changes atmospheric transmission at 2.5 km by up to 0.276. About 0.97% of sampled receivers at that altitude differ by more than 0.05. A wind-only 8 m displacement raises the maximum to 0.989. An eye-only 12 m move and a separate half-metre move across the shadow lattice give maximum atmospheric errors of 0.014 and 0.0053, respectively. Shifting the receiver coordinates by the wind displacement worsens the mean error. These observations favour live shadow updates until the atmospheric columns can share a material-space sampling lattice.

Two production simplifications remove intermediate writes. The three blur variants filter transmission and radiance and read depth from Reproject. Lightning and the atmosphere composite use that same depth texture. Removing the duplicate saves 63.3 MiB at 4K, and the 4K narrow-filter tests measured 0.030–0.046 ms less for reconstruction and filtering. All three readbacks match bit for bit in both tested scenarios. The projected shadow march with AP now starts from the sun and writes the integrated optical depth at each boundary. The same loop produces the full and tail column for the ground-shadow lookup. The three isolated moving-camera and wind replays reproduced the rendered transmission, radiance and depth. The fused AP receiver comparison differs by at most 1.20 × 10⁻⁷ in transmission over the three receiver grids. Both replays with AP disabled agreed bit for bit across the shadow and view outputs.

The offline directional renderer can share the world-grid search used by sky and solar transport. On four yaw replays, transmission and depth matched bit for bit and the relative linear radiance L1 error was at most 2.4 × 10⁻⁹. The main march under deep convection saved 0.076–0.077 ms with the same samples. The front-lit wall and sunward view cost 0.008–0.020 ms more. This test keeps the existing solar and sky source calculations and their individual blend weights.

| 4K offline scene with live shadows | Median total cloud GPU time (ms) |
| ---------------------------------- | -------------------------------: |
| Fractus                            |                        1.60–1.61 |
| Natural sunward cloud edge         |                        2.00–2.04 |
| Directly below deep convection     |                        2.03–2.09 |

The combined runs include live shadow volume, projected ground and air shadows, staged directional light at fixed optical state, the 4 × 4 view march, Reproject, narrow blur, and native reflections. The eye moves 12 m and wind offsets the visible cloud by 8 m, while the optical state used by world-light transport is pinned. These timings exclude game scheduling, the full atmosphere froxel dispatch and additional visible cloud layers. The results place the tested method near 2 ms. Reaching 1 ms would require a sizable cut in the primary march, which alone costs about 1.10–1.14 ms under deep convection. The replay, 4K comparisons and timestamp samples are in `build/cloud-world-transport/gallery/cloud-budget`.

### Shared empty-space bounds in the production renderer

In the three live-shadow profiles, the density and prefix dispatch took 0.18–0.23 ms, resampling took 0.02 ms and the projected columns plus height profile took 0.12–0.15 ms. The existing weather bounds combine each map tile's maximum profile coverage with the published top bounds of columns and convective bodies. Shadow and weather-light producers can therefore skip density evaluation at points that the mask proves empty. The remaining samples keep their original locations and extinction. The same mask is built before its first consumer and reused by the other producers. An unbound mask leaves the tile bits clear and permits the original density evaluation.

The isolated shadow speedup, including one rebuild of the mask per frame, was 0.034–0.047 ms in deep convection, 0.085–0.093 ms in fractus and 0.053–0.056 ms in the sunward view. Raw and resampled shadow volumes, projected ground shadow and AP optical depth agreed bit for bit. Adding a group-wide clear-column test or another mask lookup at the primary view samples failed to give a consistent further speedup. The voxel and local-storm shadow variants are byte-identical after compilation.

The production replay uses the fitted scattering source, its live sun, ambient and diffuse updates, and the same 4 × 4 sampling and Reproject pass in both arms. The body atlas is regenerated at every replayed phase. The records also include the simultaneous camera and wind movement, new shadow volumes and native reflections. The shadow, sun and diffuse fields, generated body, reconstructed view and reflection readbacks match bit for bit in all three cases. The preceding frozen-body runs also exercised legacy stratus and stratocumulus profiles. These data compare occupancy with and without the mask for the same renderer.

| 4K scene with live body generation                              | Without shared bounds (ms) | With shared bounds (ms) |
| --------------------------------------------------------------- | -------------------------: | ----------------------: |
| Fractus                                                         |                  2.45–2.48 |               2.27–2.29 |
| Natural sunward cloud edge                                      |                  2.34–2.37 |               2.12–2.21 |
| Directly below deep convection, repeat with 192 pairs per order |                  2.96–2.97 |               2.69–2.84 |

The ranges are the medians of two interleaved runs with reversed order. In the first two deep convection runs the total medians ranged from 2.81 to 2.91 ms before the change and from 2.86 to 3.05 ms afterwards. The combined view and light-cache interval varied despite byte-identical inputs to the view shader. The longer repeat gave paired median savings of 0.054–0.088 ms overall and 0.055–0.059 ms in the interval that includes body generation, shadows and the view guide. A separate timestamp split measured about 1.72 ms in the production main march alone. The earlier directional renderer has a different scattering source and update schedule. These replays still use loaded weather maps and exclude Skyrim scheduling and full atmospheric compositing. The 2 ms target requires further reduction of the main-view lighting work.

### Near solar probes and changing directional transport

Replacing both near-sun density probes with the extinction at the visible sample saved 0.73–0.76 ms under deep convection, 0.51–0.52 ms in fractus and 0.41 ms toward the sun. These ablations retain the existing fitted scattering response and the same view-ray sampling. The beam-only control retains the two probes and saves 0.10–0.16 ms through removal of the multiple-scattering response. Shader specialization affects both measurements. They are independent paired differences.

An experiment selected the cheap near column behind reduced far-sun depths of 8–12, retaining the local extinction at the receiver and reading both subsequent probe densities from the live weather grid. The 4K deep view saved 0.38–0.42 ms in the trace and cache interval. It retained bit-identical extinction and depth, but changed mean absolute cloud luminance by 8.6% of the reference mean. The opaque pixels with luminance error greater than 20% made up 22.4% of the opaque selection. The short-flight transmission still changes the fitted scattered-light mixture in deep shade. The coarse near column failed the appearance check. An exact skip above the published body support also preserved the rendered outputs, but increased the trace cost in the tested scenes.

The directional solver test uses a fixed, finest-detail density footprint for the world water input. This removes the camera's pixel footprint from the density sampled for transport. To read a previously built field, the receiver can move by the difference in horizontal wind offset and restore its curvature-corrected altitude. At a 0.5 m displacement, a held directional atlas differed from a fresh solve by 0.03–0.18% in relative luminance L1 across three 4K views. At 8 m, applying the wind and altitude correction reduced error in fractus and the sunward view, while increasing it slightly under the storm. The separate ground and atmospheric shadow passes remained live.

The following replay includes per-frame body generation, a shared weather bounds update, live volume and projected shadows, native sun and ambient cache slices, 4 × 4 view tracing, Reproject, blur, reflections and a 24-frame directional light rebuild. The directional producer holds its input body and wind fixed for each job. The receiver uses the last complete solution and its build wind. This replays changing bodies and wind on loaded weather maps under fixed illumination. GPU times exclude full atmospheric compositing, procedural weather-map production and Skyrim scheduling.

| Directional replay, RTX 4090 at 4K | Median cloud GPU time (ms) |
| ---------------------------------- | -------------------------: |
| Fractus                            |                  1.63–1.64 |
| Natural sunward cloud edge         |                  2.14–2.28 |
| Directly below deep convection     |                  2.23–2.28 |

The comparison with a fresh directional solve uses the same generated bodies, shadow and direct light updates, view geometry and reconstruction. Across the first atlas publication, relative L1 of the additional temporal luminance change was 0.95% under the storm, 1.82% in fractus and 2.85% toward the sun. The tested fraction with an extra change exceeding 5% was 0.006%, 5.14% and 18.79%, respectively. In the sunward isolation controls this fraction was 1.23% with wind alone and 14.15% with body progression alone. Transmission and depth matched bit for bit. A smooth density evolution can still yield a visible light change when the renderer publishes the whole solved atlas at once. Replays and raw results are in `build/cloud-world-transport/gallery/cloud-budget/live-directional-budget`, `world-light-advection`, `view-solar-cost` and `shadow-receiver`.

### Publishing directional light by domain

The five domains still solve from parent to child. Each starts from the current body state. The density producer and the light receiver share a material-space lattice. The producer maps its sample back to physical space before evaluating water and incident sunlight. Each finished domain replaces the matching solar and sky tiles in a single readable set of textures. A four-frame variant interpolates those tiles as they are written, so the main ray shader reads one texture set. The one-dispatch variant uses typed UAV loads for RGBA16F on the RTX 4090. Its radiance, transmission and depth match the scratch-and-copy variant in the sunward validation.

This comparison uses a frame-fresh directional solve with the same material lattice and matches the camera, wind and body state at each output. The metric subtracts the fresh solve's luminance change before counting the pixels with a residual greater than 5% of the brighter reference frame. The values are the largest fraction measured in a tested frame pair. The sunward replay covers every frame in the 24-frame interval. The other two replays sample around publication frames.

| 4K view                        | Whole-atlas swap | Per-domain write | Four-frame per-domain write |
| ------------------------------ | ---------------: | ---------------: | --------------------------: |
| Sunward cumulus                |           13.99% |           0.735% |                     0.0104% |
| Fractus                        |           0.352% |               0% |                          0% |
| Directly below deep convection |           0.102% |          0.0204% |                   0.000015% |

The sunward fixed-cloud control matches the fresh solve. In the wind-only control the largest cloud luminance relative L1 difference is below 0.03% with all three schedules. In the body-only control the largest fraction above the 5% step criterion falls from 13.99% to 0.711% with a direct domain write and to 0.0110% with the four-frame write. Across the moving sunward sequence the largest luminance L1 difference from the fresh solve falls from 2.68% to 1.54% with the direct write and to 1.73% with the four-frame write. The last figure includes the extra lag of the transition. The four-pixel signed-contrast relative RMSE was at most 0.88% in the blended sunward output and 1.37% across the corresponding selected storm and fractus frames. Transmission and depth match the fresh solve bit for bit. These tests use a fixed sun and a loaded weather map, with procedural body evolution. They do not cover changing incident sunlight, changing weather inputs, clipmap relocation, or the PT accuracy of the underlying transport solution.

The scratch variant increases the full-pipeline median by about 0.09–0.10 ms in all three scenes. The single in-place dispatch gives a median of 2.16 ms toward the sun and 2.19 ms under deep convection in separate runs. All 75 radiance, transmission and depth checksums across the 25 sunward captures match the scratch variant. Runtime support for typed RGBA16F UAV loads would need to be checked before using this shader on other devices.

The producer of each new directional domain can read the current frame's already generated body atlas. The view also avoids evaluating the local solar spectrum and external shadow factors when its direct and low-order local beam are all zero. The diffuse field is still evaluated there. Together these changes reproduce radiance, transmission and depth in the checked sunward and deep-convection frames. The following medians use two reversed-order runs with 192 pairs each. These are the offline directional pipeline with the in-place four-frame publication, 4 × 4 trace, original Reproject, live shadow fields, blur and native reflections. The right-hand column lists the median paired time savings from body sharing and the zero-beam early-out.

| 4K replay on RTX 4090          | Median full replay time | Pair-matched time saved |
| ------------------------------ | ----------------------: | ----------------------: |
| Fractus                        |                 1.64 ms |     −0.003 to −0.002 ms |
| Sunward cumulus                |            2.10–2.14 ms |          0.018–0.022 ms |
| Directly below deep convection |            2.11–2.14 ms |          0.061–0.068 ms |

For the directional light model, a lower reduced sun-depth cutoff and direct integration of the four disk responses give sub-0.0001% cloud luminance L1 differences in the checked deep and sunward frames. Their full-pass timings still exceed 2 ms in the paired tests. Using the native low-resolution extinction cache for the view's sampling distribution saved 0.15 ms in deep convection and 0.32 ms toward the sun in separate median runs. The latter changed summed absolute cloud luminance by up to 37% of the reference and lost some fully extinguished rays. The view continues to use its own density guide in the recommended comparison. The parallel projected shadow scan also failed to give a consistent total saving and changed the atmospheric shadow transmission slightly.

Raw results and native 4K views are under `build/cloud-world-transport/gallery/cloud-budget/progressive-directional`. The harness entry points are `progressive_directional.py` and `directional_combined.py` in `build/cloud-world-transport/gallery`. These studies leave the fitted production path unchanged and exclude the full atmosphere pass, weather-map generation, and Skyrim scheduling.

### Exact guide search and empty-space checks

One alternative packs each pair of the original 128 guide faces into an RGBA32F voxel and stores the three cuts at each four-way search node alongside them. The renderer recovers the original faces and uses the same interpolation and quadrature. Cumulative values and slopes match bit for bit, as do 4K radiance, transmission and depth in the three fitted-renderer performance cases and the deep and sunward quality cases. The deep directional replay also matches. The packed layout allocates 2.6 MiB more at 4K.

The table gives the median paired total GPU time change across two opposite-order runs with 144 pairs per order. Positive values indicate a slower frame.

| 4K replay on RTX 4090                     | Packed guide time change |
| ----------------------------------------- | -----------------------: |
| Fitted, deep convection, performance      |      −0.099 to −0.055 ms |
| Fitted, fractus, performance              |      +0.019 to +0.024 ms |
| Fitted, sunward cumulus, performance      |      +0.047 to +0.054 ms |
| Fitted, deep convection, quality          |      −0.045 to −0.027 ms |
| Fitted, sunward cumulus, quality          |      +0.164 to +0.234 ms |
| Directional, deep convection, performance |      +0.010 to +0.017 ms |

The smaller scan experiment used alternating shared-memory banks to reduce synchronization while writing the original guide. Its measured guide and per-frame outputs match, and the changes in the guide's timestamp interval are within about 0.001 ms. Hoisting the first packed node outside the march did not reverse the directional slowdown. The vacuum-only shortcut in the existing 3 × 3 blur matches the checked 4K readbacks. It saves 0.006–0.009 ms in the post-processing interval for fractus and sunward cumulus and adds 0.002–0.004 ms under deep convection. Expanding the two native solar probes into a fixed-length loop preserved transmission and depth. Its radiance readbacks differ and timing savings vary by run.

The ray test reuses the existing weather bounds to prove that a projected interval has no material. The coarse version intersects the 32 altitude bits across each 8 × 8 tile group. The hierarchical version selects a tighter horizontal bound and checks all heights. On the directional shader, binding either mask reproduces the results of the same binary with an unbound mask. Comparison with the pre-experiment directional binary has small numerical differences even when the mask is unbound. The coarse test gave no consistent full-pipeline saving in either renderer. The hierarchy added 0.065–0.073 ms to the deep directional replay. These changes were kept in the offline harness. The experiments and records are `packed_weather_guide.py`, `empty_weather_intervals.py`, `clear_cloud_blur.py` and their `cloud-budget/progressive-directional` output directories.

### Sharing the directional transport integral

The directional view can integrate skylight and the broad solar terms with the same reduced camera transmittance. When the reduced extinction factor is `r` and the accumulated water depth is `P`, the camera factor for these terms is `exp(-r P)`. Over a stratum of physical depth `t`, the integrated weight is this factor times `(1 - exp(-r t)) / r`. The replay now advances the reduced factor directly and reuses the stratum attenuation. Native opacity and the direct beam use the original physical transmittance. Sky and solar transport also share the hierarchy weights, and the advected lookup reuses the altitude calculated when sampling the receiver density. This is an offline water-only view with matching optical parameters in the transported and live lighting paths.

The narrow beam lookup can be omitted when the local beam is zero. With that change alone, checked radiance, transmission and depth agree bit for bit, and the deep directional replay saves 0.018–0.024 ms in paired measurements. A further cutoff accumulates a lower bound on reduced optical depth from the distant solar column, then from the first native near interval. It skips subsequent work once the product of the reduced sunward and camera transmittances is bounded above by 1/1024. This affects the local beam and its shallow scattering correction. The world-space diffuse sources remain available. The main view still evaluates the same NVDF density, 4 × 4 sampling and Reproject.

| 4K RTX 4090 directional replay | Full replay median with both changes | Paired median saving |
| ------------------------------ | -----------------------------------: | -------------------: |
| Fractus                        |                         1.64–1.65 ms |       0.005–0.010 ms |
| Sunward cumulus                |                         2.02–2.04 ms |       0.078–0.080 ms |
| Directly below deep convection |                         2.06–2.12 ms |       0.032–0.041 ms |

The two runs use 192 interleaved pairs each. Candidate arithmetic means are 1.75–1.76 ms, 2.15 ms and 2.16–2.24 ms, respectively. Six 4K captures per scene preserve transmission and depth bit for bit. The largest relative cloud luminance L1 difference is 0.00165%, and the largest relative RMSE of signed four-pixel cloud-luminance differences is 0.0654%. Applying the same preview tone curve and transmitted background changes any channel by at most 0.765 of an 8-bit value before quantization. The cutoff and shared integration are evaluated against the existing directional solver. They do not establish its accuracy against PT or validate changing illumination and optics in Skyrim. The inputs, timings and radiance readbacks are in `cloud-budget/progressive-directional/near-beam-budget`, produced by `near_beam_budget.py`.

### Advecting the shadow lattice

The shadow volume and the projected atmosphere use a fixed lattice in weather material coordinates. At a producer sample we add the wind displacement and restore spherical weather altitude before evaluating water. At a receiver we apply the inverse transform before querying the volume and projected shadow. This lets a held solution follow translated cloud water. It preserves the existing ground and projected filtering in the water-only fixture. The lattice anchor, sun and weather inputs can each cause a distinct update independently of wind.

The stationary controls match a fresh solve on the same lattice. With up to 8 m of pure wind, held versus fresh material-space shadows differ by at most 0.0048 in transmission across the three views and four receiver heights. Deformation remains an independent error. In the one-frame evolving-body deep case the local volume differs by up to 0.146, while the projected AP value differs by up to 0.015. At the eight-frame hold with deformation, the largest local or projected error reaches 0.682. These are receiver values before atmospheric integration.

For the one-frame evolving-body comparison, an independent water-only sun-ray march at 65,536 receiver positions separates temporal error from changes in the underlying shadows. The absolute difference between 3 m and 6 m reference steps averages 0.00010–0.00065 in transmittance. The AP temporal residual is the absolute error in the transmittance change over that frame, averaged over all tested heights and receivers. The frozen material projection's spatial error stays comparable to the fresh world projection, even where the two give different answers at a coarse boundary.

| View            | AP temporal residual, fresh world grid | AP temporal residual, held material grid |
| --------------- | -------------------------------------: | ---------------------------------------: |
| Fractus         |                                0.00159 |                                  0.00094 |
| Sunward cumulus |                                0.00547 |                                  0.00270 |
| Deep convection |                                0.00103 |                                  0.00109 |

An overlap audit found that 20–21% of the AP quadrature sites lie safely inside the 12 km local shadow volume in these views. The independent water-ray controls are produced by `material_shadow_lattice.py` under `cloud-budget/progressive-directional/material-shadow-lattice`. Updating alternate projected rows while keeping the local volume live saved 0.003–0.017 ms per frame in the two paired 4K deep-convection runs with atmospheric injection and integration. The row schedule remains an offline experiment.

The production atmosphere shader now skips the local shadow query when the projected column has full weight and height fog is inactive. The projected map edge, missing projection and height fog still use local shadowing. Across six frames in each of three 4K views, camera transmittance and cloud depth match bit for bit. The maximum cloud luminance relative L1 difference is 4.99 × 10⁻⁸ with fitted lighting and 5.53 × 10⁻⁸ with the offline directional solver. These image comparisons use height fog disabled.

With the fitted light source, the measured shadow, view-guide and atmosphere interval saves 0.016–0.024 ms across the three views in two alternating-order runs of 192 pairs each. On the RTX 4090, the resulting total medians are 2.67–2.72 ms for fractus, 2.48–2.51 ms looking toward the sun, and 3.33–3.43 ms under deep convection. The total includes live body generation, weather bounds, light caches, shadows, atmosphere injection and integration, 4 × 4 tracing, reprojection, blur and cloud reflections. It excludes procedural weather map generation, post-water composition and Skyrim scheduling. The results are in `cloud-budget/progressive-directional/atmosphere-shadow-replay`.

In the same fitted replay, replacing both near-sun probes with the receiving sample's extinction saves 0.73–0.74 ms in the combined main march and light-cache interval under deep convection. The faster frames still have total medians of 2.39–2.40 ms. Removing atmospheric cloud shadow reads as well saves another 0.048–0.050 ms in the matched shadow, view-guide and atmosphere interval. Both removals are cost controls. Meeting the full budget also requires reducing work elsewhere in the pipeline.

### Shared solar columns and view-ray atmosphere integration

Two replays kept the first high-resolution solar probe and replaced the remainder of the near optical column with a difference of stored prefixes. The local shadow volume used the same density evaluations as its shadow pass and stored an additional unexponentiated column. It changed whole-cloud luminance by 0.74–0.75% under deep convection but retained only 92% of the signed four-pixel contrast. It also added 0.12–0.17 ms across two paired runs. Using the projected atmospheric columns directly changed whole-cloud luminance by about 8%. Restricting the local volume to wet receivers reduced the deep error to 0.08% and left a 6.9–7.2% error in the sunward view.

A second replay kept both near probes and used projected atmospheric columns to populate the existing far sunlight volume. In the sunward view it changed cloud luminance by up to 44% with no reliable saving in paired whole-pipeline time. On 145 deep and 43 sunward receiver positions with reference reduced transmittance between 0.025 and 0.975, mean absolute error against native-density 3 m integration rose from 0.063 to 0.094 and from 0.105 to 0.142 respectively. The 6 m integration controls differ from the 3 m reference by 0.0021 and 0.0030. The view results use the existing steady-state scattering fit. Both prefix-sharing replays remain offline.

The weather view now evaluates the completed atmosphere cascades once per ray. Its optical strata advance in increasing distance at a fixed projected UV. Each stratum starts with the accumulated radiance and transmittance of the completed cascades, then uses the existing interpolation through the current cascade. In six moving 4K performance frames across three scenes, the filtered radiance, transmittance and depth match byte for byte. A deep-convection frame with 32 view strata gives the same result. The standard, VR and HDR grid shader variants compiled with baseline diagnostics.

Two alternating-order runs on the RTX 4090 use 144 frame pairs per order and the same pipeline coverage as above. Total medians after the change are 3.14–3.21 ms in deep convection, 2.44–2.57 ms in sunward cumulus and 2.60–2.79 ms in fractus. The median paired savings are 0.100–0.139 ms, 0.023–0.031 ms and 0.013–0.040 ms respectively. The scripts, readbacks, native deep-convection crop and timings are in `cloud-budget/progressive-directional/shared-near-solar-prefix`.

### Condensation before interface erosion

The replay publishes the un-eroded signed condensation margin, erosion strength, billow fraction and mixing width in a weather-material volume at one common macro noise mip. The consumer applies the same NVDF bands at the original coordinates and detail footprint. A control with the volume unbound reproduces cloud luminance within 1.3 × 10⁻⁸ relative L1 in the deep view. This separates the effect of interpolating the condensation field from the shader split.

At 128 × 128 × 64 over the 24 km source map, the main-view and near-probe substitution yields a mean absolute transmittance error of about 0.26 in the thin part of the sunward cloud. Extending reuse to the weather-light and shadow producers saves 0.25–0.28 ms per paired frame under deep convection including the volume build, with 6% of the original signed four-pixel contrast recovered. At 256 × 256 × 96 the saving falls to 0.12–0.22 ms and the same contrast recovers 36–38%. The original NVDF bands still run at every receiver. Their inputs have already moved because interpolation changed the support and sign of the saturation margin. Both variants remain offline.

Two controls alter existing cloud-body work without caching a new condensation field. Reusing each feeder's inlet and release calculation across neighboring body columns saves 0.006–0.010 ms in the interval that contains the body build. Full-pipeline changes are comparable to run variation. The six 4K frames preserve the number of zero-transmission pixels and have a maximum relative cloud luminance L1 difference of 6.5 × 10⁻⁹. A 3D layout with the original explicit altitude interpolation gives at most 0.04% luminance difference in the tested deep and sunward frames with no consistent GPU saving. Hardware trilinear interpolation increases the sunward thin-cloud luminance difference to 8–9%. The experiments use loaded weather maps and are in `cloud-budget/progressive-directional/shared-condensation`.

Two view sampling controls preserve the original sampling distribution and inversion. One loads the first two binary search levels once per ray. The other reuses the previous enclosing pair while the desired cumulative mass stays inside it. Both preserve radiance, transmittance and depth byte for byte in six moving 4K frames. Loading the top levels saves 0.020–0.040 ms across the two sunward runs and 0.003–0.026 ms in fractus. The deep-convection repeat with 288 interleaved pairs per order adds 0.006–0.024 ms to total time, with paired trace-and-light-cache changes within 0.002 ms. Reusing the enclosing pair adds 0.033–0.038 ms under deep convection. Both controls remain offline.

### Splitting the fitted view march

The density pass records the valid view strata. The solar pass reads their extinction and interface data and integrates the existing fitted source in ray order. The compact full-frame layout needs about 585 MiB of working textures at 4K and saves 0.16–0.18 ms in paired tests under deep convection and 0.28–0.30 ms toward the sun. Full replay medians are 3.02–3.08 ms and 2.15–2.21 ms respectively. Across six frames in the deep, sunward and fractus views, filtered transmittance and depth match bit for bit. Relative cloud luminance L1 is at most 2.13 × 10⁻⁷ and relative RMSE of signed four-pixel differences is at most 6.58 × 10⁻⁵.

Reusing the three-vector records in 56-row bands reduces working space to about 61 MiB and adds 0.64–0.74 ms relative to the original renderer in the measured deep and sunward views. A 128 MiB sparse atlas adds 1.10–1.59 ms across the three views. Moving the queue into group-local memory adds about 4 ms under deep convection. Cutting the guide scan from two barriers to one per stride gives no consistent saving. All variants remain offline.

Keeping the first near-sun probe and extending its estimated extinction to the existing handoff saves 0.26–0.33 ms in paired deep-convection runs, 0.13–0.14 ms toward the sun and 0.16–0.17 ms in fractus. Transmittance and depth match bit for bit, while the filtered cloud luminance L1 difference reaches 20%, 50% and 17% respectively. The four-pixel signed luminance-contrast projection falls to 0.61, 0.64 and 0.57. This isolates a loss of lighting detail with the density and coverage held fixed. The one-probe control remains offline.

In the compact deep replay, separate median timestamps are 0.85 ms for body generation, shadows, atmosphere, guide and light caches, 0.75 ms for the view-density pass, 0.92 ms for its solar pass, and 0.38 ms for reconstruction and reflections. With the other stages at those costs, a 2 ms frame leaves about 0.8 ms for the entire view march. The world and screen passes alone take about 1.2 ms. These RTX 4090 timings use live body motion, scripted wind and camera motion, a fixed sun and loaded weather maps. They exclude weather-map generation, final scene compositing and Skyrim scheduling. The scripts and raw results are in `build/cloud-world-transport/gallery/cloud-budget/progressive-directional/shared-condensation`.

### Full replay with the separated light sources

An atmospheric compute group evaluates the source and the Beer–Lambert integral of each cell, then composes the cells along each ray. The ordered composition of two intervals with radiance and transmission `(L_a, T_a)` and `(L_b, T_b)` is `(L_a + T_a L_b, T_a T_b)`. A prefix scan writes the existing cumulative outputs. The source history write also stays live, and the integrator uses the same half-float rounding as the original intermediate texture read.

Two reversed-order runs with 144 pairs per order measure paired whole-replay savings of 0.026–0.038 ms under deep convection, 0.044–0.047 ms toward the sun, and 0.034–0.037 ms in fractus. Full candidate medians are 2.55–2.59 ms, 2.35–2.50 ms, and 1.89–1.91 ms respectively. All 18 moving 4K frames preserve cloud transmission and depth bit for bit. Cloud luminance relative L1 stays below 3.35 × 10⁻⁷ and four-pixel signed-contrast relative RMSE stays below 1.66 × 10⁻⁴. In the fitted production shader replay under deep convection, the same comparison saves 0.017–0.023 ms per paired frame with luminance relative L1 at most 6.20 × 10⁻⁷. The performance capture uses 64, 32 and 64 atmosphere slices. Both tests use scripted camera and cloud motion with height fog disabled and exclude final scene compositing and game scheduling.

Combining nearby dark-sample world-light reads at an extinction-weighted centroid adds 0.17–0.19 ms under deep convection with the original extinction and direct samples still evaluated. The read-removal controls show why the gain is constrained. Removing the sky lookup saves 0.07–0.08 ms, removing the broad solar lookup saves 0.05–0.07 ms, and removing both saves 0.15–0.17 ms. Separately, omitting the staged light solve and publication while still generating the body and using the already published fields saves 0.12 ms. The removed-light controls measure cost and produce different lighting. The measurements and scripts are under `build/cloud-world-transport/gallery/cloud-budget/progressive-directional` in `fused-atmosphere-prefix`, `transport-quadrature` and `transport-budget-floor`.

Omitting the local solar evaluation from the directional view saves 0.39–0.40 ms under deep convection. Whole-frame medians in this cost control are still 2.14–2.16 ms. Removing both broad atlas reads gives only 0.15–0.17 ms of savings. This leaves appreciably more scope in the work that resolves the near-sun column than in regrouping the far-field reads.

### Column-only weather specialization

The weather-map producer tracks whether every contributing layout supplies column data exclusively. For that input the profile map is zero, so the main grid trace can compile out both inactive profile layers. The renderer uses the original sampling guide and chooses the specialized main-view shader only when the producer reports column-only weather and the variant is ready. Normal, VR and HDR bytecode for the generic guide and trace matches the previous build. The compiler still evaluates the same column body, turbulence, NVDF and solar probes for the active layer.

In the fitted renderer, two sets of 144 frame pairs in opposite orders give whole-replay savings of 0.13–0.24 ms under deep convection, 0.15–0.18 ms toward the sun, and 0.18–0.19 ms in fractus. The corresponding candidate medians are 2.99–3.17 ms, 2.28–2.42 ms, and 2.54–2.64 ms. Across 18 performance captures and six deep-convection quality captures, cloud luminance relative L1 is at most 4.27 × 10⁻⁶ and four-pixel signed-contrast relative RMSE is at most 0.00131. Transmittance and depth have small numerical changes. The largest absolute transmittance difference is 0.0264 and the largest image-wide mean absolute difference is 4.03 × 10⁻⁷. All 2,348 covered solar-disc pixels in each of two sunward frames retain zero transmittance.

Specializing the guide too changed its floating-point results enough to move isolated opacity samples. At two fractus frames the largest absolute transmittance difference from that experiment reached 0.25. Using the original guide eliminates those outliers while retaining the specialization in the main trace, where it saves more work. Combined timings for the separate directional renderer and the atmosphere scan give 1.72 ms in fractus, 2.12 ms in sunward cumulus, and 2.35–2.36 ms under deep convection. That transport renderer and the atmosphere scan remain offline. The three weather fixtures in this comparison publish column data only. Their timings include live cloud bodies, shadows, atmosphere, native 4 × 4 cloud tracing, reconstruction and reflections, with the sun held fixed. The comparison excludes weather-map generation and final scene compositing.

The same producer predicate now enables finite-footprint culling in the shared bounds, shadow and weather-light passes. The bounds builder skips the empty profile map, a density query outside the column footprint immediately returns empty, and the solar cache skips the inactive upper profile. The shared mask still contains the transported body bounds. Mixed maps use the original union. This uses the existing textures and dispatches. The main trace and guide bytecode is unchanged in standard, VR and HDR builds.

Two reversed-order runs with 144 paired frames each on the RTX 4090 save 0.050–0.058 ms under deep convection with fitted lighting, for total medians of 2.99–3.00 ms. The separate directional replay saves 0.056–0.065 ms, for total medians of 2.29–2.34 ms. Across six moving 4K frames each in fractus, sunward cumulus and deep convection, radiance, transmission and depth match byte for byte in both renderers. All 2,348 covered solar disc pixels in each of two sunward frames retain zero transmission. The local, projected ground and atmospheric shadow fields agree at two sampled phases per scene in the directional controls. In the fitted mixed stratocumulus and convection control, the six image comparisons and both shadow-field comparisons also agree. Its paired total time changes range from −0.033 to +0.070 ms across the two runs. Inputs, full-resolution comparisons and timings are produced by `column_shadow_bounds.py` and `check_column_shadow_fields.py` in `build/cloud-world-transport/gallery`.

Writing the native shadow evaluations and interface data to two extra 16 MiB volumes for reuse at the second solar probe adds 0.07–0.08 ms in the deep-convection replay. A conservative saturated-core cutoff and a correction to the single-tap far-column bound give no reliable whole-frame saving. The timings favour keeping the finite-footprint culling and avoiding new intermediate volumes for individual probe evaluations.

The view dispatch experiment changed the thread-group footprint while tracing the same 4 × 4 checkerboard samples. Among the five footprints tested, 8 × 8 threads gave the most consistent saving on the three column-only views. Two runs with 96 pairs per order save 0.015–0.041 ms with fitted lighting and 0.014–0.027 ms with directional lighting. In mixed weather the paired changes range from a 0.058 ms saving to a 0.105 ms increase. The runtime keeps its 8 × 4 thread group. The alternatives and matched inputs are recorded by `weather_view_groups.py`.

The deep-convection directional profile measures 1.08 ms for the main trace, 0.67 ms for body generation, shadows, guide and atmosphere, 0.11 ms for light-cache updates, and 0.37 ms for reconstruction and reflections. This leaves a gap of roughly 0.3 ms to the 2 ms target even on the faster offline pipeline. A single world-space sunward optical column shared by the far-light and shadow consumers is a candidate for reducing whole passes. The near material interface still needs native evaluation. Earlier comparisons show that directly substituting the current coarse atmospheric column for the far-light field can change sunward luminance by 44%. A common field needs a sampling footprint that resolves the same transitions for all receivers.

### Building one sunward column for light and shadows

The offline atlas integrates weather water along parallel solar rays. Its transverse coordinates are the intersections of those rays with a world reference plane. Each column stores the cube root of integrated water extinction and the corresponding solar transmittance at 65 boundaries. One extra slice records the first occupied boundary. A 256 × 256 transverse lattice covers a 24 km square at the tested settings. The far-sun builder, atmospheric lighting and projected ground shadow read the same atlas. The existing local-shadow texture is reconstructed from prefix differences, which replaces its separate density integration. Covered projected ground columns also reuse the first occupied boundary. Uncovered far and projected queries still have their existing paths. The primary view and both native near-sun probes are unchanged.

The table reports total medians and median paired differences on an RTX 4090. Each range covers two 144-pair 4K runs in opposite orders. These fixtures use a fixed sun with elevation about 53°, moving cameras and live bodies. The replay includes body generation, light caches, shadows, atmosphere, native 4 × 4 tracing, reconstruction and reflections. It runs on loaded weather maps before final game compositing.

| Replay and atlas                                                  | Total (ms) | Paired saving (ms) |
| ----------------------------------------------------------------- | ---------: | -----------------: |
| Directional deep convection, 256² horizontal planes               |  2.17–2.19 |        0.091–0.099 |
| Directional sunward cumulus, 256² horizontal planes               |  1.92–1.96 |        0.131–0.133 |
| Directional deep convection, 128² horizontal planes               |  2.13–2.18 |        0.115–0.121 |
| Directional deep convection, 256² curved altitude boundaries      |  2.20–2.21 |        0.066–0.069 |
| Fitted mixed stratocumulus and convection, 256² horizontal planes |  3.84–3.87 |        0.048–0.081 |

In the 256² horizontal comparison, all captured screen transmission and depth outputs match their controls. The largest relative luminance L1 difference is 0.11% in deep convection, 2.77% toward the sun and 6.85% in the fitted mixed fixture. Signed four-pixel contrast in the mixed fixture projects at 0.91 onto the original image differences. In the sunward view, the far-light substitution alone changes luminance by 0.58–0.82% in two frames. The shadow substitutions together change it by 1.97–2.01%. A pronounced square patch of bright foreground air in the baseline sunward crop is weaker in the shared-atlas result.

The second atlas places the boundaries at spherical weather altitudes. Its denser sampling near cloud base follows `0.4 s + 0.6 s²`, where `s` is the normalized boundary index. This keeps the altitude lattice fixed across camera grid shifts. In independent water-only checks, the mean absolute transmittance error against native density integrated at 3 m steps falls from 0.241 to 0.210, from 0.344 to 0.248, and from 0.262 to 0.140 for transitional rays below deep convection, sunward cumulus and fractus, respectively. These sets select matched receivers with true transmission between 0.025 and 0.975. For the 24 transitional receivers inside deep convection the error increases from 0.289 to 0.352. Convergence controls at 6 m differ from the 3 m references by 0.007–0.011 below the clouds and 0.018 inside deep convection. The results constrain the shadow column approximation independently of the cloud-lighting fit.

In a separate fixed-water check, the eye moves one metre across a transverse grid boundary. Both stored channels of the curved atlas agree bit for bit at all 48,864 common world-space probe positions in the two scenes. The horizontal atlas changes its vertical bounds when the camera moves its snapped center. It changes sampled shadow-edge transmittance by 0.047–0.051 on average and by up to 0.737. The two selected sunward frames in both atlas layouts preserve zero view transmittance at all 2,348 occluded solar-disc pixels.

The atlas remains offline. These runs leave deep convection above 2 ms and show unresolved contrast changes in mixed weather. The replay and water-ray checks are in `shared_sun_atlas.py` and `shared_sun_atlas_reference.py` under `build/cloud-world-transport/gallery`, with timings and captures in `cloud-budget/progressive-directional/shared-sun-atlas`.

### Reading the curved column without a Cartesian copy

The direct-read replay removes the 256 × 256 × 64 local-shadow reconstruction dispatch and its 8 MiB write. The atmospheric receiver, ground receiver and mean-height profile read the curved solar atlas. Receivers outside its coverage use the projected fallback. The local-only interface maps the legacy box entry to the producer's coordinates and evaluates the difference of the two column boundaries. Both linear and explicit clamp interpolation are tested. The cloud trace, near-sun probes and screen reconstruction use the same binaries as the copy-based control.

All radiance, transmittance and depth readbacks match the curved-atlas control byte for byte in two deep and two sunward 4K frames. Relative to that control, median paired total savings under deep convection are 0.005–0.027 ms across two reversed runs of 144 pairs. Relative to the directional renderer's original shadows, paired total savings are 0.106–0.109 ms under deep convection and 0.115–0.120 ms toward the sun. Candidate medians are 2.13–2.32 ms and 1.97–2.11 ms, respectively. These directional fixtures use the finite PT export box in the view shader. In each paired experiment the box is common to both arms. These medians apply to the boxed scenes.

The ground and atmosphere probes compare actual reader functions with native-density solar integration at 3 m spacing. Each view has 11,520 receivers at five heights over the same region. The table is for receivers whose reference transmittance lies between 0.025 and 0.975. The differences between the 3 m and 6 m reference integrals average 0.00026–0.00035 over all receivers. For the local-only box, whose control is the Cartesian reconstruction of the same curved atlas, the mean absolute change from direct sampling is 0.000004–0.000367 across these views.

| View            | Transitional receivers | Ground MAE, original → direct | Atmosphere MAE, original → direct |
| --------------- | ---------------------: | ----------------------------: | --------------------------------: |
| Deep convection |                    311 |                 0.290 → 0.217 |                     0.255 → 0.217 |
| Sunward cumulus |                    362 |                 0.307 → 0.227 |                     0.283 → 0.227 |
| Fractus         |                    400 |                 0.356 → 0.181 |                     0.283 → 0.181 |

A separate 4K compute dispatch measures one ground query per pixel on a synthetic rising surface. The linear-sampler dispatch goes from 0.103–0.104 ms to 0.069 ms, and explicit clamp interpolation goes from 0.113–0.114 ms to 0.078 ms. These are incremental GPU costs for the isolated reader, outside the cloud replay totals. The test does not reproduce the occupancy or material dependencies of a Skyrim terrain draw.

For the fitted mixed map, preserving the original far-light cache and using the new curved field only for shadows reduces the two-frame relative luminance differences to 0.168–0.169%. Signed four-pixel contrast projections onto the control are 1.0012–1.0013. The shadow and atmosphere interval saves 0.032–0.042 ms per paired frame, with total paired differences between a 0.007 ms saving and a 0.025 ms increase. Full medians remain 3.88–3.89 ms. This limits the usefulness of additional shadow scheduling changes for the full performance target on the fitted path. The scripts and readbacks are `direct_sun_shadow.py` and `direct_sun_shadow_probes.py` under `build/cloud-world-transport/gallery` and the `shared-sun-atlas/direct-read` output directory.

The whole-weather replay clears the PT export box in both the view and the nominal world-light layout. A GPU readback confirms that the layout publisher passes the cleared bounds to the water producers. The mixed directional replay also uses the fitted renderer's guide shader and weather-map assets. Its screen transmittance matches the fitted renderer bit for bit in two frames. Its mean luminance in the common cloud mask is 1.32 times the fitted result, and its signed four-pixel contrast projects at 0.47 of the fitted differences. These are substantial differences between the light sources even at matched view extinction.

With both export boxes cleared and the original far-light cache retained, the direct-read change saves 0.100–0.101 ms in directional deep convection for full medians of 2.28–2.35 ms. Toward the sun it saves 0.126–0.130 ms, with medians of 1.97–1.98 ms and cloud luminance relative L1 changes of 1.91–1.95%. It saves 0.051–0.063 ms over the original directional shadows on the whole mixed map, with full medians of 3.15–3.16 ms. The mixed main-view and cache interval is about 1.92 ms on its own. Within that directional comparison, replacing the shadows changes cloud luminance by 0.127–0.128% in the two checked frames. Transmission and depth match bit for bit in all six checked directional frames. The whole-weather inputs, GPU layout readback and timing are recorded by `mixed_directional_shadow.py` and `direct_sun_shadow.py`.

### Main-view costs on the whole weather map

Carrying a completed atmosphere-cascade prefix through the directional view ray saves 0.072–0.080 ms in paired mixed-weather replays. Candidate medians are 3.03–3.07 ms. Two checked 4K frames match in transmission, depth and luminance. Deep convection saves 0.004–0.009 ms, while the sunward view adds 0.063 ms in both runs. Making the atmosphere lookup common to the two shading branches adds 0.033–0.053 ms on the mixed map. The largest transmission difference after that merge is 0.00146, with an image-wide mean absolute difference below 6.22 × 10⁻⁹.

Two matched runs remove particular light sources from the mixed main view to isolate their costs. The cache updates, density march, native 4 × 4 sampling, reconstruction and reflections still run. The cost differences include changes in the compiled shader.

| Mixed main-view control                     | Paired total saving |  Full median |
| ------------------------------------------- | ------------------: | -----------: |
| Omit local solar column and incident colour |        0.71–0.77 ms | 2.36–2.38 ms |
| Omit world-solar and broad-sky reads        |        0.24–0.37 ms | 2.88–2.92 ms |
| Omit both                                   |        0.92–1.15 ms | 2.06–2.13 ms |

At native trace samples the mixed rendering gets about 67.5% of its luminance from transported solar light, 11.0% from broad skylight, 19.7% from the forward sky and foreground air, and 1.9% from the explicit local solar term. The local beam also corrects the transported solar term. The explicit local solar term supplies 82–83% of the thin-cloud luminance in the sunward view. Applying atmospheric transmission to broad skylight changes mixed mean luminance by about 1%, so this correction cannot explain the directional view's 32% excess over the fitted mixed view. The accounting from the native trace reconstructs the measured radiance within 0.036%. These replays are generated by `directional_view_air.py` and `directional_lighting_sources.py`.

Keeping every dispatch in the same order and moving the timestamps puts the mixed main trace at 1.59 ms. Body generation and staged world transport account for about 0.16 ms, shadow and atmosphere preparation including the view guide for 0.54 ms, the two view-light caches for 0.14 ms, the screen reconstruction and filter for 0.34 ms, and reflections for 0.056 ms. The three timing passes measure independent medians.

The world-solar cache can store its contribution as an intercept and a multiplier of the local beam before the positive clamp. Resolving this affine expression after cascade interpolation keeps transmission and depth exact in the two mixed checks. The largest relative luminance L1 difference is 4.71 × 10⁻¹⁰. In the tested shader, moving the cache reads ahead of the native column adds 0.216–0.263 ms per paired frame. Bounding the direct, narrow and transported-beam terms against 1% of retained luminance adds 0.374 ms in both runs. The bound includes the maximum narrow response over incoming and outgoing optical depths at the current scattering angle. In six mixed and six sunward 4K frames, the bound preserves transmission and depth bit for bit and changes relative luminance L1 by at most 6.86 × 10⁻⁶. Its largest signed four-pixel difference RMS relative to the control is 0.086%. The timing rules out this placement of the bound. These results are generated by `directional_beam_bound.py`.

Using a loop for the two directional near-sun probes reduces the mixed shader's DXBC temporary registers from 139 to 128 and its static instruction count from about 8,178 to 6,270. The captured results agree across mixed, deep and sunward weather. Looping saves 0.023–0.040 ms in the mixed trace-and-cache interval, with paired full-frame differences from a 0.039 ms saving to a 0.050 ms increase. Deep convection adds 0.053–0.082 ms and the sunward view adds 0.005–0.008 ms in the same full replay. The smaller binary gives no consistent full-pipeline improvement.

### Parallel water evaluation in the shared sun atlas

Each group evaluates the original 64 midpoint intervals for eight columns, retaining the same density, weather coordinates and curved altitude boundaries. One lane per column performs the original ordered accumulation in shared memory. The group then encodes the two channels at the same output boundaries. This adds no textures or dispatches. A four-column group gives mixed paired times ranging from a 0.018 ms saving to a 0.010 ms increase.

| 4K replay with the eight-column builder |    Full median |  Paired saving | Preparation interval saving |
| --------------------------------------- | -------------: | -------------: | --------------------------: |
| Mixed stratocumulus and convection      | 3.020–3.109 ms | 0.010–0.030 ms |              0.015–0.017 ms |
| Deep convection                         | 2.309–2.311 ms | 0.003–0.027 ms |              0.013–0.028 ms |
| Sunward cumulus                         | 2.009–2.040 ms | 0.002–0.011 ms |              0.006–0.010 ms |

All six checked 4K frames preserve transmission and depth bit for bit. Relative luminance L1 is at most 6.06 × 10⁻⁸. All 2,348 covered solar-disc pixels retain zero transmission in each sunward frame. In the atlas itself, the mean absolute transmission difference is at most 2.09 × 10⁻⁷ and the largest individual difference is 0.01465 across the two mixed and two sunward audits. The small mean therefore coexists with local differences in the input to shadow receivers. The paired changes isolate the atlas builder under the same view shader and inputs. The replay covers body generation, directional transport, shadows, atmosphere, trace, reconstruction and reflections with loaded weather maps and a fixed sun. All atlas and directional changes described here remain offline. The builder and replay are in `parallel_sun_column.py`.

### Sharing the native density evaluator

One shader loop evaluates the visible collision and then both sunward probes at the same density call site. The view retains its ray footprint, and the sunward probes retain their physical interval footprints and their original quadrature. In the mixed directional shader this reduces static DXBC instructions from 8,178 to 4,381 and temporary registers from 139 to 119. The full replay still takes longer. The paired changes are +0.067–0.158 ms for mixed weather, +0.092–0.096 ms in deep convection and +0.042–0.050 ms in the sunward view. The fitted renderer independently shows increases of +0.029–0.082 ms, +0.024–0.038 ms and +0.036–0.068 ms for the same scenes. These measurements hold the shared producers fixed for each pair.

Across the mixed, deep, sunward and fractus captures, the largest image-wide mean absolute transmission difference is 7.08 × 10⁻⁹, and the largest individual difference is 0.00306. Relative cloud luminance L1 is at most 6.01 × 10⁻⁶. The largest signed four-pixel contrast RMS error relative to its control is 0.080%. The two mixed three-frame sequences have no detected extra luminance changes above 5% in the common cloud mask. The similar output and longer GPU time rule out shader fusion as a performance improvement in these fixtures. Its source and replay are in `unified_weather_optics.py`.

The solar probe endpoints currently always use a linear erosion ramp. Using its closed-form integral in place of the generic powered ramp keeps transmission and depth exact in the two mixed and two sunward checks, with relative radiance L1 below 7.69 × 10⁻⁸. The paired mixed full-frame changes range from a 0.021 ms saving to a 0.103 ms increase. Both deep and sunward runs also give no consistent saving. The fallback view integrator retains its generic ramp. The replay is in `linear_weather_intervals.py`.

### Spatial reuse of the native sun probes

The fitted main view records the world positions and shell extent of its shaded collisions. The diagnostic uses the 4 × 4 performance-mode replay with a 0.5 march step scale, yielding 24 optical strata per supported interval. The default medium preset uses a scale of 0.8. The capture records every tested probe at phase 8 and reconstructs its position in wind-relative weather coordinates. In the measured fitted views the positive solar extents all reach 250 m, producing the fixed 31.25 m and 156.25 m offsets. The table counts the distinct eight-corner samples that would cover every second-probe query. It assumes exact knowledge of which cells the camera queries and excludes allocation, padding, and texture reads.

| View                               | Native calls per probe | Trilinear points at 8 m |   At 16 m | At 32 m |
| ---------------------------------- | ---------------------: | ----------------------: | --------: | ------: |
| Mixed stratocumulus and convection |              5,332,375 |               5,593,857 | 1,943,158 | 568,067 |
| Deep convection                    |              5,190,918 |               3,146,526 |   741,722 | 160,665 |
| Sunward cumulus                    |              2,237,195 |                 186,476 |    31,734 |   6,126 |
| Fractus                            |              2,514,327 |               1,993,937 |   463,723 | 107,964 |

The first probe has a similar distribution. Eight-metre reuse over all queried cells has no fresh-build arithmetic advantage on the mixed scene even under ideal allocation. The 16-metre lattice has roughly 2.7 queries per required sample there. Filling complete four-cell bricks and their one-sample halo on the fixed world origin needs 8.85 million density evaluations for the second probe at 16 m, or 2.50 million at 32 m. The sparse-cell and brick counts come from `solar_probe_occupancy.py`.

To test the optical limit independently of cache design, the view evaluates the eight vertices of the second-probe lattice directly. All inputs, including moving body water, are fresh for each query. The visible receiver and the first solar probe still use their original native density and footprints. The interpolation follows the wind-relative horizontal frame and true weather altitude. The numbers are 4K visual differences from two phases of the fitted replay. This deliberate reevaluation is an appearance control.

| Second probe  | Relative luminance L1 | Cloud pixels with more than 5% error | Four-pixel detail error (relative RMS) |
| ------------- | --------------------: | -----------------------------------: | -------------------------------------: |
| Mixed, 16 m   |                 0.52% |                           0.75–0.76% |                             13.2–13.3% |
| Mixed, 32 m   |            1.25–1.27% |                           3.21–3.35% |                             24.3–24.6% |
| Sunward, 16 m |            2.89–2.96% |                           6.31–6.49% |                             23.2–25.8% |
| Sunward, 8 m  |            1.05–1.08% |                           1.86–1.92% |                             13.5–14.7% |

Transmission and depth are bitwise exact in these captures. None of the experiments changes the direct solar-disc compositing. The angular sensitivity of the sunward thin clouds separates this case from the mixed deck, despite the greater theoretical cache reuse there. The interpolation leaves local relief errors well above the whole-cloud means, so a global coarse cache for that second probe would miss the appearance target. The visual control is in `solar_probe_lattice.py`.

The live-cache replay selects the 845 most reused 8 m bricks from the recorded mixed view. Each chosen brick receives at least twice as many recorded queries as it has nodes, including its interpolation halo. These bricks contain 616,005 nodes and cover 58.1% of the recorded second probes before fading at faces adjoining uncached space. Each frame evaluates the current weather at the selected nodes and packs extinction and erosion edges into a 3D RGBA16F atlas. The page map stays fixed. Probes outside the map and on its fade boundary can still evaluate the native density. The oracle selection omits the cost of discovering pages at runtime.

At phase 8, the atlas version keeps transmission and depth bitwise exact. Relative luminance L1 is 0.049%, and signed four-pixel difference RMS is 0.55% of the control. No common-mask pixel changes by more than 5% in that capture. Across two timing orders, the whole replay is 0.301–0.333 ms slower. Moving the timestamps around the atlas dispatch measures 0.040 ms for the build and a further 0.272–0.316 ms increase in the interval containing the main view and reconstruction. The measured increase remains even if the atlas build could be eliminated. This rules out the current per-probe lookup and fall-back design. The replay, builder and page assets are in `solar_probe_cache.py` and `view-air/solar-probe-cache`.

### Decoupling the number of solar evaluations from view extinction

The first experiment holds the fitted solar response across two or four successive wet view strata. The view still evaluates independent native extinction, atmospheric perspective and the receiver's incident spectrum and sky. A gap resets the held light. The locally gated pair also resets across a separation of 40 m, a sufficiently large change in receiver extinction or a directly lit forward-scattering interface. A second experiment holds only the two integrated water columns of the near-sun segment and evaluates the far column, receiver escape, sky and scattering response at each view sample. Its refactored control keeps transmission and depth bitwise exact in the checked mixed frame and has a relative radiance L1 difference of 5.67 × 10⁻⁶.

The third experiment gathers two view strata and shades at their absorbed-opacity centroid. It accumulates the camera-side coefficient of the direct, local multiple-scattering and outgoing-distance terms independently. Its single-stratum control uses one exact receiver and has a relative radiance L1 difference of 2.16 × 10⁻⁶. The changed instruction ordering can affect a small number of opacity and depth pixels. The following measurements use the mixed fitted renderer at 4K with native 4 × 4 checkerboard, 24 strata per supported interval and a fixed sun.

| Solar evaluation                            | Relative luminance L1 | Common cloud pixels over 5% luminance error | Four-pixel signed detail error (relative RMS) | Paired GPU time change |
| ------------------------------------------- | --------------------: | ------------------------------------------: | --------------------------------------------: | ---------------------: |
| Hold whole response, pairs                  |            4.89–4.94% |                                  42.6–43.0% |                                    41.0–41.8% |    −0.130 to −0.113 ms |
| Hold whole response, quartets               |          11.61–11.74% |                                  76.8–77.2% |                                    55.0–56.0% |    −0.346 to −0.330 ms |
| Hold whole response, locally gated pairs    |            2.66–2.68% |                                  26.0–26.5% |                                    13.5–13.8% |    −0.071 to +0.143 ms |
| Hold only near columns, pairs               |            3.89–3.93% |                                  17.6–18.1% |                                    42.8–44.0% |    −0.037 to +0.041 ms |
| Hold only near columns, locally gated pairs |            2.07–2.10% |                                  9.58–9.96% |                                    13.5–13.7% |    −0.030 to −0.001 ms |
| Shade at the paired absorption centroid     |            1.75–1.78% |                                  4.65–4.69% |                                    37.8–38.1% |    −0.095 to −0.043 ms |

The 4K sunward pair control with the whole response held has 5.64–5.81% relative luminance L1 and about 55% of common cloud pixels over 5% error. Full-response holding preserves transmission and depth bit for bit. The largest absolute transmission difference in the centroid replay is 0.00464, with image-wide MAE at most 3.47 × 10⁻⁷. In a separate three-frame mixed check of the locally gated near-column pair, transmission and depth remain bitwise exact. Subtracting the original frame-to-frame luminance change leaves an additional change over 5% at 2.50–2.55% of common cloud pixels. The greatest speedup in the table still leaves 3.49–3.53 ms in mixed weather and changes its appearance. The experiments use `view_solar_quadrature.py`, `view_near_solar_quadrature.py` and `paired_solar_integration.py`.

As a separate cost control, removing both fitted solar and ambient cloud radiance from the main view leaves the cloud density and atmosphere, light cache updates, shadows, reconstruction and reflection passes live. Two paired runs give full medians of 2.08–2.14 ms at step scale 0.5. At the default medium step scale of 0.8, the fully shaded renderer takes 2.94–3.00 ms and the light-removal control takes 1.81–1.83 ms. In this comparison only the main view step scale changes. The 4 × 4 checkerboard, ray range, shadow range and post-processing configuration stay fixed. The checks are generated by `fitted_view_budget_floor.py`.

Changing the same fitted 4K frame from 24 to 15 strata saves 0.802 ms in each paired run. In the mixed image it also changes transmittance by more than 0.05 at 231,619 pixels and retains 0.212 of the original signed four-pixel cloud luminance differences under projection. Relative luminance L1 is 6.66%. The faster step setting is a separate quality level.

The source-path diagnostic records which of the profile-map and transported-column routines each native view sample and both near-sun probes can reach. Of 518,400 rays in the mixed scene, roughly 467,800 reach both routines, 30,500 reach the profile routine alone, and 20,000 reach neither. With the current 8 × 4 dispatch, 14,971–14,975 of 16,200 groups reach both. This records calls needed by the current implementation, including samples that eventually have zero extinction. It bounds the gain from selecting an existing source-specific shader for entire groups without first changing how the two sources are represented. The replay is in `cloud_weather_paths.py`.

#### Overlap at individual density samples

At the default medium step scale of 0.8, both source branches enter at about 91.0% of 5.73 million view samples and 96.9% of 6.85 million near-sun probes in each of two mixed-weather frames. Both sources actually contribute positive extinction at 2.14% of all view samples and 4.16–4.17% of all near-sun probes. This measures overlap after shaping at individual positions. Adjacent positions can belong to different sources, and the near-sun interval integrator can use a dry endpoint's signed margin when the other endpoint is wet.

Two 144-pair runs per control omitted one source only at the two near-sun probes. Omitting the profile route saves 0.304–0.312 ms in the interval with the view trace and light caches. Omitting transported columns saves 0.309–0.314 ms. Each control changes the incident light. These savings are independent and include compiler specialization effects.

The shared NVDF prototype keeps both condensate envelopes and reads each band at most once where the UV and mip agree. The three output textures for radiance, transmittance and depth agree bit for bit in the checked 4K frame. The trace and light-cache interval costs 0.014–0.019 ms more in two reversed-order RTX 4090 runs. The results favour proving that each source can contribute before evaluating its full shape. A source-specific support check would also need to preserve the signed endpoints used by the near-sun quadrature. The scripts are `weather_source_overlap.py`, `weather_density_cost.py` and `shared_weather_interface.py` in `build/cloud-world-transport/gallery`.

#### Source-specific conservative bounds

The live weather-bounds producer also writes three separate altitude masks for the base profile, upper profile and columns with transported bodies. Each source keeps its existing map registration. Readers use the masks at the positions already selected by the view march or its two near-sun probes. The column cull preserves the column evaluator's dry return value. The view cull also skips samples proved entirely empty. The third variant omits individually empty profiles and restores their signed margins if the adjacent endpoint in the same solar-interval channel is wet.

The audit reads the published masks and evaluates unmodified shapes at the same points. In two moving mixed-weather phases, the profile masks clear 8,310–8,328 of about 5.73 million view samples and 28–40 of about 6.85 million near-sun probes. The column mask clears 455,366–455,596 view samples and 362,970–363,716 near-sun probes. No cleared source in these samples contributes positive extinction. The sparse overlap between the two shaped water fields therefore gives little leverage to these pre-shaping ranges.

| 4K RTX 4090 mixed-weather replay              | Full median (ms) | Median paired time change (ms) |
| --------------------------------------------- | ---------------: | -----------------------------: |
| Column cull at view samples and solar probes  |      2.915–2.964 |               +0.003 to +0.019 |
| Column cull with view-sample rejection        |      3.016–3.135 |               +0.076 to +0.101 |
| Independent culls with signed-margin recovery |      3.240–3.260 |               +0.160 to +0.183 |

Each range comes from two opposite-order runs of 144 pairs. The timings include the additional mask writes, both near-sun probes, all existing cloud-light updates and 4 × 4 reconstruction. Matched control medians range from 2.919 to 3.035 ms. In two checked phases the column cull reproduces the three screen outputs. The other variants change relative luminance L1 by at most 7.16 × 10⁻⁸, with a maximum absolute transmission difference of 0.00049 and small depth readback differences. All variants remain offline. The producers, diagnostics and raw timing summaries are in `weather_source_bounds.py`, `audit_weather_source_bounds.py` and the `source-bounds` output under `build/cloud-world-transport/gallery`.

### Far solar depth and scattering cost

The fitted view was tested with the shared curved solar column at the 250 m handoff. It retained both native near probes, the original far cache for the opposite column, and the original diffuse-light generator. Filtered transmission and depth match bit for bit in the four checked 4K images. Relative linear cloud luminance L1 changes by 8.65–8.93% in mixed stratocumulus and convection and by 19.21–20.23% looking toward the sun. The shared lookup adds 0.429–0.532 ms per paired frame in the mixed replay. Paired differences in the sunward replay range from a saving of 0.003 ms to an increase of 0.007 ms.

At the same handoff positions, a 3 m midpoint integration of native weather extinction at macro mip zero provides a reference for reduced solar transmission. The density evaluator retains interface erosion and uses a fixed detail mip of −2 instead of the camera footprint. The table selects wet receivers where reference transmission is between 0.025 and 0.975 and the handoff is fully covered by both fields. The old far cache uses its own filter and quadrature. The comparison tests depth representation independently of the scattering response and of image radiance.

| View                                 | Receivers | Original far cache MAE | Shared solar column MAE | 6 m reference MAE |
| ------------------------------------ | --------: | ---------------------: | ----------------------: | ----------------: |
| Deep convection, transported columns |        67 |                  0.332 |                   0.159 |            0.0025 |
| Mixed stratocumulus and convection   |       185 |                  0.202 |                   0.100 |            0.0023 |
| Sunward cumulus                      |       708 |                  0.376 |                   0.155 |            0.0022 |

At the default medium step scale of 0.8, an ablation retains both near probes, the far solar-disc taps and the direct beam while removing the view's fitted multiple-scattering response and the receiver calculations it uses. The median paired savings on the RTX 4090 are 0.149–0.159 ms in mixed weather and 0.049–0.066 ms in sunward cumulus. The mixed cost control still measures 2.88–2.89 ms. Both tests use the live 4K cloud replay with 4 × 4 tracing, shadows, atmosphere, reconstruction and reflections. They use loaded maps and a fixed sun and exclude final scene composition and Skyrim scheduling. Scripts and raw timing summaries are under `build/cloud-world-transport/gallery` in `shared_far_direct.py`, `far_column_reference.py` and `fitted_response_cost.py`.

### Performance-mode weather matrix

The RTX 4090 replay uses 4K 4 × 4 tracing and captured 32 km view and 12 km shadow ranges. The main comparison uses step scale 0.8. Six weather fixtures cover transported fractus, sunward cumulus, a deep tower viewed from below, profile-only stratus and stratocumulus, and a profile deck mixed with transported convection. The measured graph includes live body generation where present, bounds, weather light caches, native cloud shadows, atmosphere injection and integration, Reproject, blur and reflections. The captures use loaded weather maps, a fixed sun and camera and wind movement. Procedural weather-map production, final scene composition and Skyrim scheduling are outside the replay.

Each row pools two runs with 96 samples per renderer per run. The slowest phase is the largest median among the 48 replay phases. The maximum records the slowest individual timing in the same pool. The table uses the rebuilt worktree shaders before the profile-only view change.

| Weather                                   | Median (ms) | Slowest phase median (ms) | Observed maximum (ms) | Frames within 2.5 ms |
| ----------------------------------------- | ----------: | ------------------------: | --------------------: | -------------------: |
| Fractus                                   |       1.923 |                     2.740 |                 3.120 |            149 / 192 |
| Sunward cumulus                           |       1.819 |                     2.602 |                 2.884 |            158 / 192 |
| Under deep convection                     |       2.535 |                     3.180 |                 3.624 |             92 / 192 |
| Stratus                                   |       2.420 |                     2.992 |                 3.382 |            102 / 192 |
| Stratocumulus                             |       2.256 |                     3.069 |                 3.850 |            107 / 192 |
| Mixed deck and convection                 |       3.280 |                     3.932 |                 4.328 |              0 / 192 |
| Mixed deck and convection, step scale 0.5 |       4.289 |                     4.660 |                 5.265 |              0 / 192 |

Performance mode now selects the profile-only grid shader when both the column and transported-body views are absent and the specialization is available. Its main march and near-sun probes compile out that density branch. The four checked stratus and stratocumulus frames match transmittance and depth bit for bit. The maximum cloud luminance relative L1 difference is 0.00195%, and the signed four-pixel difference projection stays within 0.001% of unity. Paired whole-frame savings are 0.082–0.102 ms for stratus and 0.080–0.111 ms for stratocumulus.

In each of two sunward frames, all 2,348 covered solar-disc pixels retain zero transmission with the rebuilt worktree shaders. A separate view experiment integrates solar sources linearly between fully shaded receivers. It keeps native extinction, depth and local atmosphere at every stratum. In one mixed-weather frame, placing an anchor every other wet stratum changes relative luminance L1 by 4.19% and gives 32.84% relative RMS error on signed four-pixel luminance differences. Every fourth stratum raises those errors to 15.48% and 50.17%. Shortening the interval on separation, density and accumulated optical-depth changes brings them to 0.039% and 1.57%. The same rule gives 0.163% and 4.64% toward the sun. Adaptive interpolation adds 0.522–0.542 ms in the two mixed timing runs. The replays and timings are produced by `weather_budget_matrix.py`, `profile_weather_specialization.py` and `interpolated_cloud_solar.py` under `build/cloud-world-transport/gallery`.

#### Mixed-weather pass attribution and sampling controls

A 288-frame single-arm run moves the timestamps between existing dispatches. Independently measured stage medians are 0.653 ms for body generation, bounds, shadows, guide and atmosphere, 0.181 ms for cloud-light caches, 1.550 ms for the main march and 0.386 ms for reconstruction and reflections. The total median is 3.314 ms. The three slowest phase medians range from 3.772 to 3.958 ms. Their march medians range from 2.285 to 2.562 ms and their world-preparation medians range from 0.645 to 0.652 ms.

The guide-plan experiment computes the original seven-bit search bin for every stratum in the first weather interval before dispatching the view. Four bins fit in one 32-bit word. The view uses the original optical-depth interpolation on the two faces of that bin and keeps the original search in later intervals. The plan occupies 7.91 MiB at step scale 0.8 and 11.87 MiB at 0.5. The 0.8 and 0.5 captures preserve luminance, transmission and depth. At 0.8 the plan costs 0.103–0.105 ms in the split timestamps and shortens the march by 0.092–0.094 ms. Reading the top three cuts once per ray reduces plan cost to 0.091–0.096 ms. The march saves 0.090–0.095 ms with those cuts.

Two controls submit the same shader and dispatch list in both interleaved arms. Their paired differences are 0.108 and 0.112 ms. The comparison therefore also runs each arm in a freshly initialized, continuous 288-frame replay. In the control, guide, guide, control order, the two control medians are 3.389 and 3.392 ms and their slowest phase medians are 3.882 and 3.652 ms. The two guide medians are 3.422 and 3.538 ms and their slowest phase medians are 3.783 and 3.908 ms. The observed maxima are 4.270–4.271 ms for the controls and 4.382–4.509 ms for the guide. The production view continues to search the guide in the march.

A separate control omits only solar lighting once view transmission falls below a selected value. Extinction, ambient lighting, foreground air and depth continue to use their original samples. The checked 4K frame reproduces transmission and depth for all three thresholds. The table gives signed four-pixel luminance difference RMS relative to the original spatial differences.

| Tail threshold | Cloud luminance relative L1 | Four-pixel relative RMS | Paired saving in trace and light caches |
| -------------- | --------------------------: | ----------------------: | --------------------------------------: |
| 0.005          |                      0.526% |                   2.48% |                          0.041–0.048 ms |
| 0.02           |                      2.460% |                   6.50% |                          0.091–0.093 ms |
| 0.05           |                      6.073% |                  12.57% |                          0.128–0.133 ms |

These thresholds remain offline. The captures use the same mixed sky and RTX 4090 4K 4 × 4 settings as the matrix. The scripts are `mixed_weather_pass_cost.py`, `weather_guide_plan.py`, `weather_guide_plan_cost.py`, `isolated_guide_replay.py` and `cloud_solar_tail.py`.

#### Native solar specialization and full cache refresh

The mixed fixture's 512² profile map has zero upper-channel coverage in every texel. The lower-only shader uses the existing base specialization on the main march and both near-solar probes. It reduces the compiled DXBC temporary count from 127 to 108. In two 4K frames the maximum relative luminance L1 difference is 1.70 × 10⁻⁷, with a maximum transmission difference of 0.00293 and small depth differences.

The shared-chord variant evaluates the shell coefficients once for the forward and opposite solar legs. The opposite leg is capped at the support length and can return that cap before solving a distant intersection. Both 4K frames match luminance, transmission and depth. The narrow-state variant lowers precision for selected stored scattering coefficients and the signed interface values passed to interval integration. It keeps position, extinction and camera-depth accumulation in full precision. Its maximum luminance relative L1 difference is 0.00256% and transmission and depth match in both frames.

Each timing case runs separate initialized 288-frame sequences in control, variant, variant, control order. The view uses 4K 4 × 4 sampling, step scale 0.8, native weather light and shadows, and the same loaded mixed sky as the matrix.

| Variant      | Control median (ms) | Variant median (ms) | Variant slowest phase median (ms) | Variant observed maximum (ms) |
| ------------ | ------------------: | ------------------: | --------------------------------: | ----------------------------: |
| Lower-only   |         3.031–3.038 |         2.870–3.012 |                       3.164–3.375 |                   3.758–3.950 |
| Shared chord |         2.882–2.976 |         2.942–2.993 |                       3.206–3.303 |                   3.820–3.991 |
| Both         |         2.959–2.988 |         2.943–2.959 |                       3.228–3.271 |                   3.794–3.916 |
| Narrow state |         2.899–2.958 |         2.928–2.941 |                       3.168–3.173 |                   3.839–3.919 |

A separate 576-frame replay forces a full cache refresh every 48th phase with the same input sky and sun direction. It uses the production sparse direct and ambient seeds, their upsample dispatch and the 24-slice diffuse rebuild. The 12 refresh frames take a median of 0.304 ms in the light-cache interval, compared with 0.179 ms in the intervening frames. Refresh-frame total median and maximum are 2.963 ms and 3.862 ms. The other frames give 3.039 ms and 4.179 ms. This trigger isolates the full producer work under the tested optical state. The remaining high frame times appear in the steady view workload as well. The scripts are `native_solar_specialization.py` and `native_solar_rebuild_cost.py`. These variants remain offline.

#### Staged native density and lighting in mixed weather

The density pass keeps the native strata, extinction, foreground atmosphere, lightning and opacity termination. Each shaded stratum stores its distance, optical thickness, two signed interface values and two extinction values in full precision. The lighting pass retains both native near-sun probes and the fitted scattering response. In the parallel variant its three response coefficients replace the input optical properties in place. A final pass then applies them in the original camera-ray order. The comparison uses the existing Reproject, blur and reflection passes.

Timings use the same RTX 4090 and 4K 4 × 4 mixed-weather fixture, with four independently initialized 288-frame sequences in control, variant, variant, control order for each row. Scratch figures are texture payloads. The full-frame layouts reserve capacity for two occupied intervals per ray.

| View organization                              | Step scale | Scratch (MiB) | Control median (ms) | Candidate median (ms) | Candidate slowest phase median (ms) | Candidate observed maximum (ms) |
| ---------------------------------------------- | ---------: | ------------: | ------------------: | --------------------: | ----------------------------------: | ------------------------------: |
| Full frame, serial lighting                    |        0.8 |           366 |         3.046–3.056 |           2.692–2.758 |                         3.080–3.215 |                     3.584–3.949 |
| Full frame, one stratum per lighting thread    |        0.8 |           366 |         3.022–3.025 |           2.810–2.851 |                         3.075–3.166 |                     3.740–3.771 |
| Full frame, two strata per lighting thread     |        0.8 |           366 |         2.899–2.960 |           2.686–2.710 |                         2.935–3.009 |                     3.509–3.672 |
| Full frame, vector records and serial lighting |        0.8 |           372 |         2.920–3.014 |           2.694–2.744 |                         2.952–2.995 |                     3.572–3.690 |
| Two bands reusing vector records               |        0.8 |           187 |         2.981–3.004 |           2.833–2.887 |                         3.071–3.129 |                     3.556–3.741 |
| Four bands reusing vector records              |        0.8 |            94 |         3.015–3.032 |           2.963–3.035 |                         3.202–3.412 |                     3.896–4.094 |
| Full frame, two strata per lighting thread     |        0.5 |           579 |         3.838–3.896 |           3.346–3.373 |                         3.578–3.749 |                     4.102–4.165 |

For the two-strata variant, the six consecutive-phase captures in two moving groups at step scale 0.8 and the two captures at 0.5 have relative luminance L1 below 0.00061% and signed four-pixel luminance difference RMS below 0.079% of the control contrast. Some transmission and depth pixels differ after numerical reordering. The largest absolute transmission difference is 0.001465. There are zero additional luminance changes above 5% in the common-cloud selection between adjacent checked phases. Both sunward frames reproduce transmission and depth bit for bit. All 2,348 masked disc pixels in each frame still have zero transmission.

The best parallel layout at 0.8 reduces frames above 3.5 ms from 34 to five across the two measured runs, and all 576 candidate frames exceed 2.5 ms. Four bands reduce storage substantially and show no consistent whole-frame saving. At 0.5 the larger full-frame allocation still leaves 176 of 576 frames above 3.5 ms. The dispatch layouts remain offline. The replay and timing summaries are produced by `staged_native_cloud_trace.py` under `build/cloud-world-transport/gallery`.

#### Native shape evaluation and record occupancy

The profile lookup experiment repeats the existing peak extinction and interface width across the height rows of the profile texture. Shallow low-cloud samples then read the coverage, density scale, peak extinction and interface width together. The deeper and upper profiles still read the normalization height from the original metadata row. A second variant delays the spherical Worley coordinates until the profile actually samples Worley. These experiments use the same texture dimensions and leave the original weather maps intact. Their checked mixed and stratocumulus output textures for radiance, transmission and depth match bit for bit.

The convective variant uses the parent eddy radius to reject all three zero-valued displacement folds beyond the parent support. The second variant also applies an upper bound on the variance of the retained air fraction to bypass an inactive NVDF interface. Both preserve the signed margin of dry samples, which is needed when the other end of a solar interval contains water. The checked mixed and sunward output textures match bit for bit.

The four timing sequences per row each advance 288 frames from independent initial state. They use RTX 4090, 4K, 4 × 4 tracing, step scale 0.8 and the loaded weather suite.

| Weather and variant                                          | Control median (ms) | Candidate median (ms) | Candidate observed maximum (ms) |
| ------------------------------------------------------------ | ------------------: | --------------------: | ------------------------------: |
| Mixed, packed profile lookup                                 |         2.961–3.022 |           2.953–2.992 |                     3.810–3.824 |
| Mixed, packed lookup and deferred Worley coordinates         |         3.002–3.052 |           2.953–2.960 |                     3.806–3.886 |
| Stratocumulus, packed profile lookup                         |         2.154–2.201 |           2.123–2.126 |                     3.065–3.134 |
| Stratocumulus, packed lookup and deferred Worley coordinates |         2.159–2.209 |           2.182–2.349 |                     2.966–3.069 |
| Mixed, convective parent support                             |         2.987–3.030 |           3.013–3.041 |                     4.017–4.110 |
| Mixed, convective parent and NVDF support                    |         2.997–3.010 |           3.016–3.059 |                     3.956–3.995 |

These variants remain offline. The packed lookup gives small median savings in some conditions. Upper-profile performance and transitions between weather types were outside the paired atlas tests. The convective cutoff reduces the mathematical work at some positions and fails to reduce the measured frame time. The experiments are `profile_density_layout.py` and `bounded_cloud_interface.py`.

In six moving phases, mixed weather uses a mean of 6.59–6.61 shaded strata per checkerboard ray at step scale 0.8. The maximum is 15. A buffer with capacity 12 would exceed its limit for 0.39–0.41% of mixed rays, 0.99–1.01% of rays under deep convection and 0.06–0.08% in fractus. The sunward capture fits all rays within 12. At scale 0.5 the tested mixed rays use 10.27–10.29 strata on average, with a maximum of 23. A capacity of 12 would overflow 33.8–34.1% of those rays. A capacity of 18 would overflow 0.76–0.78%. These measured distributions from `native_cloud_record_counts.py` guide scratch sizing. Geometry permitting two disjoint cloud intervals still requires a complete overflow path.

The capped staging experiment reserves 12 records at step scale 0.8 and 18 at 0.5. The gather records the true count. A ray above capacity bypasses staged lighting and compositing, and the original fused shader writes its complete result in an overflow pass. This retains all of its camera and solar samples.

| Step scale | Scratch (MiB) | Control median (ms) | Candidate median (ms) | Candidate slowest phase median (ms) | Candidate observed maximum (ms) | Frames above 3.5 ms, control → candidate |
| ---------- | ------------: | ------------------: | --------------------: | ----------------------------------: | ------------------------------: | ---------------------------------------: |
| 0.8        |           152 |         2.948–2.996 |           2.844–2.888 |                         3.075–3.267 |                     3.711–3.981 |                            28 → 6 of 576 |
| 0.5        |           223 |         3.792–3.864 |           3.543–3.582 |                         3.784–3.856 |                     4.340–4.491 |                         507 → 348 of 576 |

The capped run checks six moving phases in mixed weather and deep convection at scale 0.8, two additional mixed frames at 0.5, and two sunward frames at 0.8. The mixed checks have relative luminance L1 below 0.00061%, signed four-pixel luminance difference RMS below 0.079%, and a maximum absolute transmission difference of 0.001465. Transmission and depth are bitwise identical in the deep and sunward checks. All 2,348 masked disc pixels per sunward frame remain fully extinguished. The reduction in scratch still leaves the mixed weather above budget and the extra dispatches remain offline. The replay is in `capped_native_cloud_trace.py`.

One final fused control iterates the original one or two ordered weather-shell intersections directly. It bypasses the sort used by the path that can contain a separate cirrus sheet, and uses the existing depth distribution and quantiles. The output textures match bit for bit in two frames each of mixed weather, stratocumulus and sunward cumulus. Independent mixed medians are 2.872–2.876 ms for the control and 2.866–2.967 ms for the candidate. The combined view and lighting interval stays between 1.803 and 1.814 ms across both paths. The fused control remains offline. The replay is in `cloud_grid_segments.py`.

#### Reconstructing a missing near-sun probe

The existing view sample and the native second solar probe are 156.25 m apart for the full 250 m near integration. Two single-probe variants reconstruct the original 31.25 m probe from those endpoints. One interpolates extinction and signed interface directly. One adjusts the interpolated extinction by the clipped ramp at the reconstructed interface. A third variant spends its one native probe at the first moment of the original integral for an affine extinction field, `55/128` of the extent, then estimates both original nodes from its slope relative to the view sample. Each uses the original extinction and view samples.

| Single-probe estimate               | Mixed luminance L1 | Mixed four-pixel detail error | Sunward luminance L1 | Sunward four-pixel detail error |
| ----------------------------------- | -----------------: | ----------------------------: | -------------------: | ------------------------------: |
| Original far endpoint, linear       |         4.46–4.47% |                    55.9–56.0% |         14.65–16.18% |                      55.3–63.5% |
| Original far endpoint, clipped ramp |         4.45–4.46% |                    54.8–55.2% |         16.31–17.94% |                      54.1–62.3% |
| Affine first moment                 |         7.54–7.61% |                    70.1–70.5% |         26.69–27.40% |                      75.0–79.5% |

The output transmission and depth match bit for bit in these checks. The clipped ramp control gives 2.913–2.966 ms in the independent mixed timing runs, with stock medians at 3.019–3.030 ms. An oracle classifies the 8 × 4 trace groups from the raw RGB differences before reconstruction. At an RGB tolerance of 1% with a radiance denominator floor of 0.005, groups whose every ray passes cover 1.97–2.23% of the original shaded strata in mixed weather and 0.73–0.95% in the sunward fixture. The estimate excludes routing overhead and assumes that the true error is known. The three reconstructions remain offline. The experiments are in `solar_endpoint_quadrature.py` and `solar_endpoint_oracle.py`.

#### Skipping directional scattering when the emitter is absent

The performance view can use a shader variant that compiles out both near directional probes and their scattering response. The renderer selects it when the current directional irradiance is zero or the full traced region is below the selected emitter's atmospheric horizon. It uses the current scene light when the night caster has switched away from the astronomical sun. The bound encloses the trace positions in a sphere with radius equal to the trace range. The sphere bounds both the maximum projection onto the emitter direction and the maximum planetocentric radius. The disc radius and a floating-point margin protect the original penumbra. Ambient lighting, camera extinction, foreground atmosphere and lightning use their usual inputs.

The first implementation evaluated the horizon branch in the lit shader. On the daylight control it gave inconsistent overall timings and increased the view and cache interval by roughly 0.04–0.10 ms. The production variant is selected once per dispatch. The generic, column-only and profile-only directional variants reproduce the previous DXBC. Normal, VR and HDR compilation of the additional shader has no new diagnostics.

The 4K mixed-weather timings use 4 × 4 tracing, step scale 0.8, 32 km trace range and two 288-frame runs per arm. One control sets the astronomical source to −12° while freezing the other astronomical inputs. The other uses an above-horizon scene light with zero RGB to exercise the no-caster case independently of geometry. These controls retain the same atmosphere and light-cache dispatch graph in both arms.

| Selected emitter state                 | Control median (ms) | New median (ms) | New observed maximum (ms) | New frames within 2.5 ms |
| -------------------------------------- | ------------------: | --------------: | ------------------------: | -----------------------: |
| Zero scene-light RGB                   |         2.997–3.075 |     1.867–1.884 |                   2.68288 |                571 / 576 |
| Emitter fully below the traced horizon |         2.863–2.903 |     1.762–1.786 |                   2.59379 |                573 / 576 |

Mixed-weather moving frames reproduce radiance, transmission and depth bit for bit at daylight, twilight, zero moonlight, and nonzero moonlight. A rising-emitter control switches between the two shaders within each of two three-frame sequences and reproduces all their outputs. All 2,348 covered solar-disc pixels in each of two sunward frames still have zero transmission. In the deep-convection and fractus no-caster checks the generic variant can recompile the density arithmetic differently from the column-only shader. The largest absolute transmission difference is 0.00635 and the image-wide mean stays below 3.78 × 10⁻⁷. Relative linear luminance L1 is below 0.000085% in all of these no-caster checks and the four-pixel luminance difference RMS is below 0.026% of control contrast. The controls measure frames eligible for the optimization. The fraction of eligible frames during a normal day and night cycle has not been measured in the game. The replay and shader validation are in `weather_unlit_grid.py`.

#### Compact staged trace with one atmosphere integral

The density dispatch records each occupied stratum's distance, optical depth, extinction and signed interface. Mixed profiles also retain the erosion exponent at full precision. The lighting dispatch evaluates both native near-sun probes and accumulates the original foreground air and cloud scattering together in ray order. This removes the second atmosphere integration from the earlier split. The density dispatch still computes flash attenuation when lightning requires it. The replay selects storage for one or two intervals from the camera's position and the roots of the inner cloud shell. It reserves the full stratum budget for every possible interval. The mixed fixture has no active upper-profile channel, which the replay verifies on the input map.

The RTX 4090 replay uses 4K, native 4 × 4 tracing, step scale 0.8, and 32 km view range. Each row uses four independently initialized 288-frame runs in control, candidate, candidate, control order. The timing includes world preparation, light caches, atmosphere, Reproject, blur and reflections.

| Weather                   | Scratch (MiB) | Control median (ms) | Candidate median (ms) | Slowest candidate phase median (ms) | Candidate peak (ms) | Candidate frames within 2.5 ms |
| ------------------------- | ------------: | ------------------: | --------------------: | ----------------------------------: | ------------------: | -----------------------------: |
| Mixed deck and convection |           156 |         2.991–3.021 |           2.741–2.765 |                         3.028–3.113 |               3.649 |                        0 / 576 |
| Under deep convection     |           127 |         2.241–2.249 |           2.093–2.130 |                         2.349–2.376 |               2.927 |                      529 / 576 |
| Sunward cumulus           |           245 |         1.819–1.826 |           1.668–1.679 |                         1.936–1.942 |               2.515 |                      575 / 576 |
| Fractus                   |           245 |         1.891–1.908 |           1.714–1.716 |                         1.930–1.969 |               2.681 |                      573 / 576 |

Across two sequences of three consecutive moving frames per weather, the reconstructed transmission and depth match bit for bit. The largest relative linear luminance L1 difference is 0.00060%. The largest signed four-pixel luminance difference RMS is 0.068% of the control contrast. The common cloud mask has zero additional adjacent-frame luminance changes above 5%. Each sunward phase with a solar mask keeps all 2,348 covered disc pixels at zero transmission.

In mixed weather the number of frames over 3.5 ms falls from 28 to eight at scale 0.8. The view and light interval accounts for most of the excess in the slowest candidate frames. At step scale 0.5 the scratch rises to 245 MiB. The median moves from 3.802–3.862 ms to 3.400–3.415 ms, the candidate peak reaches 4.314 ms, and the count above 3.5 ms goes from 504 to 222. The two checked frames at 0.5 still match transmission and depth bit for bit, with four-pixel luminance difference RMS below 0.079% of the original contrast.

The split stays offline. The mixed median still exceeds 2.5 ms, and the extra scratch ranges from 127 to 245 MiB at the tested settings. The replay and validation reports are in `cloud_density_lighting_split.py` and its `cloud-density-lighting-split` output under `build/cloud-world-transport/gallery`. The tests use loaded weather maps and generated cloud bodies. Skyrim scheduling, procedural weather-map production, active lightning, and a mixed sky with nonzero upper-profile coverage are outside these checks.

#### Sharing the smaller turbulence bands across low-cloud sources

This replay preserves the macro condensate envelopes of the baked profile deck and transported convection. The body retains its longest NVDF band. The two shorter bands use a single displacement when the two prepared interfaces overlap, with weights continuous in the signed mixing margins. Their independent density scales, base fades and wet-core limits still apply. A control uses the same refactored preparation and applies each original NVDF function separately. The comparison keeps the native view strata, two near-sun probes, physical trace range and Reproject.

Two three-frame sequences at 4K show why global mean brightness is an insufficient acceptance criterion. With sharing in the view and its near-sun probes, mixed-weather cloud luminance L1 changes by 0.700–0.732%, while the signed four-pixel luminance difference RMS error is 35.2–37.4% of the original contrast. In each captured frame 6,693–7,803 pixels change transmission by more than 0.05. Subtracting the original change between adjacent frames leaves additional luminance changes above 5% for 2.04–2.08% of the common cloud mask. Separate NVDF in the same refactor limits four-pixel error to 0.068%, maximum transmission difference to 0.0000611 and additional changes above 5% to zero in that mask. In two checks each of pure stratus and pure stratocumulus, where there is only one source, four-pixel error is below 0.22% and transmission changes by at most 0.000245.

The mixed-weather timings use the RTX 4090, default step scale 0.8, native 4 × 4 sampling and four independent 288-frame runs per comparison in control, candidate, candidate, control order.

| Model                                                       | Control median (ms) | Candidate median (ms) | Candidate observed maximum (ms) |
| ----------------------------------------------------------- | ------------------: | --------------------: | ------------------------------: |
| Shared interface in view and near-sun probes                |         2.952–3.052 |           2.930–2.995 |                           3.911 |
| Shared also in guide, shadows, light caches and reflections |         3.027–3.039 |           3.060–3.072 |                           4.063 |
| Separate interfaces with the same preparation refactor      |         2.928–2.993 |           3.079–3.092 |                           3.855 |

The overlap counter finds both sources in range of the shared bands for only 10.27–10.30% of about 12.58 million combined camera and near-sun samples per frame. The measured sharing leaves the expensive macro evaluators in place and gives no consistent full-frame saving. The renderer retains its original fronts. The source, metrics and timings are in `shared_low_cloud_front.py` and its `shared-low-cloud-front` output under `build/cloud-world-transport/gallery`.

#### Caching only the stratiform macro noise

The offline producer evaluates the native spherical Worley mosaic at fixed wind-relative coordinates for the stratiform period of 2,300 m. It stores the original mip zero and mip two samples in a two-channel half-float texture. The camera march and the two solar probes keep their original receiver positions, weather profiles, saturation rules and NVDF. They read the cache only at its matching period and mip. Other samples use the native Worley call, with a continuous fade at the atlas boundary. The original guide, world shadows and light caches serve both arms.

| Sample spacing, horizontal × vertical | Atlas (MiB) | Visible and mip-two samples, four-pixel detail error | Mip-two probes only, four-pixel detail error |
| ------------------------------------- | ----------: | ---------------------------------------------------: | -------------------------------------------: |
| 64 × 16 m                             |        48.5 |                                           34.3–34.6% |                                   6.84–6.93% |
| 32 × 12 m                             |       258.8 |                                           17.0–17.1% |                                   2.56–2.61% |

These errors are RMS of signed four-pixel luminance differences relative to the original contrast in two 4K mixed-weather phases. The finer atlas with mip-zero substitution changes transmission by more than 0.05 at about 38,000 pixels per frame. Substitution in only the mip-two solar probes preserves camera transmission and depth bit for bit. It alters local radiance despite retaining both probe locations and the native NVDF.

At 4K and step scale 0.8, the two reused atlases give mixed-weather medians of 2.86–2.98 ms and 3.01–3.03 ms, against matched references of 2.89–2.97 ms and 3.02–3.05 ms respectively. The four runs in each comparison advance 288 frames per run in control, candidate, candidate, control order. Rebuilding the 48.5 MiB atlas every frame gives 3.88–3.90 ms against 2.96–3.01 ms. Returning a constant before the lookup at either supported mip lowers the median by only about 0.06–0.10 ms. That last control changes the shape and serves only to measure cost. The original macro evaluator remains in the renderer. The source and metrics are in `stratiform_macro_cache.py` and the `stratiform-macro-cache` output under `build/cloud-world-transport/gallery`.

#### Publishing empty altitude bands with the transported cloud body

The generator can publish one 32-bit mask per horizontal atlas cell. A bit is set when every retained-air node touched by that altitude band is zero. The tested interval includes the full 30%-of-height displacement, capped at 520 m, plus vertical interpolation and a 2 m rounding margin. A separate mask builder examines the four horizontal texture neighbours together. The integrated builder records each column before half-float rounding and the reader intersects its four neighbours with one gather. A view sample or either native solar probe skips the eddy work only when the analytic inlet is also zero. It returns the existing resting-column density and signed edge in that case.

The mask occupies 64 KiB for the tested 128² body atlas. With separate generation, the daylit mixed view gives medians of 3.019–3.023 ms and matched references of 2.888–3.010 ms. The reordered shader with the mask check disabled measures 3.011–3.042 ms against 2.884–3.001 ms. Each comparison uses two 288-frame candidate runs in between its two reference runs. Both the mask builder and full renderer are included in the timing.

The integrated producer gives mixed-weather medians of 3.031–3.094 ms and a peak of 3.936 ms, against reference medians of 2.908–2.986 ms. Its counters skip 0.983–0.987 million of about 11.85 million column evaluations per frame in two sampled phases (8.3%). The individual sampled strata are unchanged. Across six consecutive-phase captures in two moving groups per weather, the SHA-256 digests match for all 72 reconstructed radiance, transmittance and depth textures. The four weathers are mixed stratocumulus and convection, deep convection viewed from below, fractus and sunward cumulus. Each of two measured sunward frames preserves zero transmission for all 2,348 covered solar-disc pixels. The optimization remains offline because setup and sampling cost outweigh the saved eddy work. The replay, timings, counters and texture checks are in `cloud_body_zero_air.py` and its `cloud-body-zero-air` output under `build/cloud-world-transport/gallery`.

#### Four-word cloud records and geometric capacity

Each native weather sample currently sets its erosion exponent to one. Profile sampling writes only the signed edge, and blending a column into the profile keeps that exponent. The split therefore carries four full-precision words per low-cloud record: camera distance, view optical depth, signed edge and extinction. The fixture's upper-profile channel is empty. The half-float comparison packs only edge and extinction, leaving camera geometry, optical depth and output transmission at their original precision.

The 2D layout groups 32 neighbouring rays per stratum. A parallel comparison stores the outgoing water depth from the density pass, then shades two strata per thread. It stores source RGB over the consumed material records and applies foreground atmosphere once in the ordered resolve. The in-place dispatch uses typed UAV loads from an RG32 texture. The 3D layout and serial 2D layout use ordinary SRV reads.

Four independently initialized 288-frame sequences were run per comparison in control, candidate, candidate, control order on the RTX 4090. The daylit mixed weather uses 4K, 4 × 4 tracing, 32 km view range and step scale 0.8.

| Record layout                                         | Scratch (MiB) | Control median (ms) | Candidate median (ms) | Candidate peak (ms) | Frames over 3.5 ms, control → candidate |
| ----------------------------------------------------- | ------------: | ------------------: | --------------------: | ------------------: | --------------------------------------: |
| Four full-precision words, 3D                         |         126.6 |         2.898–3.018 |           2.701–2.703 |               3.738 |                           30 → 1 of 576 |
| Four full-precision words, 2D                         |         126.6 |         2.886–3.015 |           2.702–2.735 |               3.599 |                           30 → 5 of 576 |
| Three words with half-precision material, 2D          |          94.9 |         2.952–2.961 |           2.714–2.729 |               3.929 |                           23 → 8 of 576 |
| Five words with parallel lighting and ordered resolve |         158.2 |         2.904–2.916 |           2.781–2.826 |               3.748 |                           33 → 8 of 576 |

A separate timestamp run with the full-precision 3D layout measures stage medians of 0.897 ms for preparation and light caches, 0.481 ms for the density gather, 0.861 ms for lighting and foreground atmosphere, and 0.382 ms for reconstruction and reflection. The lighting and atmosphere stage is the largest part of the trace. The parallel version's lighting and resolve together take 0.941 ms in the corresponding run. At step scale 0.5 the full-precision 3D record uses 197.8 MiB. It reduces mixed median time from 3.766–3.816 ms to 3.402–3.403 ms and peak to 4.252 ms.

The GPU keeps the full native stratum count and march extent. For a camera outside the inner sphere, positive radial projection at all four frustum corners proves there is only one possible interval. This shrinks full-precision scratch from 245.2 to 126.6 MiB in the sunward fixture. In fractus the second interval is possible in only 16 of the 135 tile rows over the saved camera sequence. Its ray must enter the inner sphere and also leave it before the trace limit. Using bounds on the projections of all rays in a tile row reserves double capacity only in that band. The 2D row layout then uses 140.6 MiB at full precision and reproduces all 18 output textures from the full-capacity layout in the six checked frames.

With these capacities, the sunward 3D trace runs at a median of 1.667–1.677 ms and peaks at 2.475 ms. The deep-convection 3D trace runs at 2.105–2.139 ms and peaks at 2.999 ms. The fractus row layout runs at 1.718–1.730 ms and peaks at 2.729 ms. Their matched reference medians are 1.804–1.812 ms, 2.246–2.296 ms and 1.903–1.909 ms respectively. Each scene uses the same four-run schedule as mixed weather.

The 3D and three-word 2D layouts reproduce transmission and depth bit for bit across 24 moving 4K frames spanning mixed weather, deep convection, sunward cumulus and fractus. The largest relative luminance L1 difference is 0.00059% for the full-precision records and 0.00912% for the packed material. The largest four-pixel signed luminance difference RMS is 0.068% and 0.247% of the original contrast respectively. Neither adds luminance changes above 5% to the common cloud mask between checked adjacent phases. Each of two sunward captures has 2,348 covered disc pixels and both layouts keep them all at zero transmission. The full-precision 3D layout also preserves transmission and depth in the two fine-step checks.

The record layouts remain offline. No measured mixed candidate reaches the 2.5 ms median target. The script, phase timing reports and native-resolution comparisons are in `cloud_record_layout.py` and its `cloud-record-layout` output under `build/cloud-world-transport/gallery`.

#### Staging anvil water and lightning

The staged trace can also carry the upper profile's signed interface and extinction. Both profiles still use the same native density and sun probes. The full-precision dual-profile layout uses 185.9 MiB. Storing only the upper interface and extinction as half-floats uses 156.2 MiB. Camera distance, optical depth and the lower profile retain full precision in both layouts.

The anvil replay adds an existing mature storm map to the mixed deck and convective columns. In each of six moving frames about 15,300–15,700 valid records contain upper water. Between 188 and 207 contain water from both profiles. A fixed flash fixture exercises the active and pending channels with both the shared atmosphere and the legacy 32³ aerial perspective. In both storage formats, filtered transmission, depth, both raw flash channels and both Reproject flash histories match bit for bit. The largest relative RMS error in signed four-pixel cloud luminance differences is about 0.068%. There are zero additional luminance changes above 5% in adjacent phases in the common-cloud selection.

The RTX 4090 timing uses native 4K resolution, the 4 × 4 performance checkerboard, step scale 0.8 and four runs of 288 frames in control, candidate, candidate, control order for each row.

| Anvil fixture and record layout | Fused control median (ms) | Staged median (ms) | Staged peak (ms) | Frames over 3.5 ms, fused → staged |
| ------------------------------- | ------------------------: | -----------------: | ---------------: | ---------------------------------: |
| Daylight, full precision        |               3.314–3.365 |        3.118–3.131 |            4.021 |                    170 → 64 of 576 |
| Flash, full precision           |               3.348–3.360 |        3.196–3.239 |            4.077 |                    191 → 73 of 576 |
| Daylight, packed upper material |               3.306–3.318 |        3.143–3.168 |            4.230 |                    149 → 75 of 576 |
| Flash, packed upper material    |               3.389–3.393 |        3.189–3.229 |            4.186 |                    208 → 78 of 576 |

Packing the upper field saves 29.7 MiB of scratch. The full-frame timings show no consistent saving from packing. Moving the timestamps between existing passes shows what adding the anvil costs before the view march. Cloud body generation, bounds and local shadows increase together from 0.268 to 0.456 ms. Projected shadows rise from 0.142 to 0.336 ms. The guide and atmosphere rise from 0.278 to 0.306 ms. These are separate stage medians. The fixtures reuse the captured atmosphere inputs and exclude the final flash glow composite, procedural weather-map production and Skyrim scheduling. Reports and native-frame comparisons are in `cloud_staged_weather.py` and its `cloud-staged-weather` output.

#### Opaque shadow columns

The projected-shadow trial stops integrating the receiver-side prefix after its optical depth reaches 24 and the tail beyond the local box is complete or equally opaque. It then searches from the receiving side for the first wet node so the ground-shadow entry remains unchanged. The stored projected prefix differences stay within `exp(-24)` in transmission. In two 4K phases each of mixed weather and the anvil, the maximum projected transmission difference is 3.78 × 10⁻¹¹. Reconstructed cloud radiance, depth and transmission and the projected first-cloud boundary all match bit for bit.

The projected trial changes the mixed median from 2.787–2.819 ms to 2.728–2.808 ms and the anvil median from 3.160–3.167 ms to 3.130–3.132 ms. The mixed count above 3.5 ms goes from four to seven of 576, and the anvil count from 76 to 87. One control frame measures 11.116 ms. Peak and counts are reported from the raw timings, including that sample. The projected cutoff provides no consistent end-to-end improvement.

Two local-shadow trials use serial light columns, one with an exact zero-transmission skip when the R16 output is already below the rounding threshold. Both preserve wrap resets and the original sample positions. Serial summation changes at most 74 stored voxels by up to 0.000244 in the checked 256 × 256 × 64 volumes. The cutoff and regular serial outputs match each other in all four captured frames. Reconstructed cloud outputs match the original parallel scan bit for bit. Serial increases the anvil median from 3.121–3.140 ms to 3.487–3.530 ms. Serial with the cutoff gives 3.276 ms against its matched control of 3.125–3.170 ms. The existing local parallel scan remains preferable. These trials are in `opaque_projected_shadow.py` and its output folder.

#### Parallel density in the projected shadow

The projected shadow can distribute density evaluations across a group before writing the original ordered optical thicknesses. With the shared atmosphere active, four adjacent light columns share a 64-thread group. Sixteen lanes per column evaluate the original midpoint samples, with at most 96 samples per column and a group-shared array of 1.5 KiB for extinction. One lane per column then sums toward the receiver in the original order. The existing dispatch also writes the mean shadow by height. The geometry and density evaluation are shared with the serial ground-shadow path used when the projected volume is absent.

In 38 native 4K captures across mixed weather, daylight and flash anvil clouds, the legacy atmosphere, sunward cumulus, stratus, stratocumulus, fractus and deep convection, all filtered transmission and cloud depth values match bit for bit. The largest signed four-pixel cloud-luminance difference is 0.018% relative RMS, with zero added adjacent-frame changes above 5% in the checked common-cloud masks. The regrouped shader can round intermediate coordinates differently. The largest measured raw projected transmittance change is 0.0090 and the largest ground-shadow transmittance change is 0.00393. The largest ground-shadow entry-coordinate change is 0.1875 game units, about 2.7 mm.

The following RTX 4090 runs isolate the production shadow dispatch with the full-precision staged view enabled in both arms. Each comparison uses four 288-frame runs in control, candidate, candidate, control order at 4K with the 4 × 4 checkerboard and step scale 0.8. The weather, camera, light-cache schedule and Reproject are common to both arms.

| Weather fixture           | Serial projection median (ms) | Grouped projection median (ms) | Grouped peak (ms) | Frames over 3.5 ms, serial → grouped |
| ------------------------- | ----------------------------: | -----------------------------: | ----------------: | -----------------------------------: |
| Mixed deck and convection |                   2.706–2.784 |                    2.679–2.683 |             3.770 |                         0 → 2 of 576 |
| Daylight anvil            |                   3.102–3.142 |                    2.873–2.903 |             3.703 |                       66 → 28 of 576 |
| Anvil with flash          |                   3.151–3.190 |                    2.941–2.957 |             3.974 |                       69 → 24 of 576 |

The preparation interval in the daylight anvil drops from 1.083–1.092 ms to 0.861–0.864 ms. The mixed scene records 148 of 576 grouped frames within 2.5 ms. Neither anvil case reaches 2.5 ms in these runs. Two additional 6-frame sequences with the projected AP UAV unbound, one mixed day and one legacy flash, preserve the reconstructed view bit for bit. The C++ dispatch mirrors the shader's grouping in the existing pass. The replays are in `parallel_projected_density.py` and `runtime_projected_density.py`.

Across 20 shared-atmosphere volume comparisons, the integrated atmospheric transmission matches bit for bit. The daylight atmospheric radiance differences are at most 0.00098. In the flash fixture a single half-float channel changes by one representable step, from 205.625 to 205.75. The same two flash captures retain both original lightning channels and both Reproject histories bit for bit. All 2,348 pixels of the fully obscured solar disc still read zero transmission in each of two sunward frames.

The stock fused view uses the same projection dispatch without the staged trace's extra buffers. The following comparison includes the same live preparation, cloud tracing, atmosphere, Reproject, blur and reflections. The fixtures use loaded weather maps, a fixed solar direction and scripted camera movement. Final scene composition and Skyrim scheduling remain outside the recorded interval.

| Weather fixture                   | Serial projection median (ms) | Grouped projection median (ms) | Grouped peak (ms) | Frames over 3.5 ms, serial → grouped | Grouped frames within 2.5 ms |
| --------------------------------- | ----------------------------: | -----------------------------: | ----------------: | -----------------------------------: | ---------------------------: |
| Sunward cumulus                   |                   1.827–1.833 |                    1.786–1.788 |             2.675 |                         0 → 0 of 576 |                   570 of 576 |
| Fractus                           |                   1.888–1.914 |                    1.903–1.904 |             2.852 |                         0 → 0 of 576 |                   554 of 576 |
| Stratus                           |                   2.174–2.185 |                    2.169–2.173 |             2.946 |                         0 → 0 of 192 |                   166 of 192 |
| Stratocumulus                     |                   2.284–2.458 |                    2.209–2.212 |             3.324 |                         0 → 0 of 192 |                   154 of 192 |
| Deep convection viewed from below |                   2.252–2.325 |                    2.205–2.252 |             3.856 |                         0 → 2 of 576 |                   438 of 576 |
| Mixed deck and convection         |                   2.882–3.011 |                    2.806–2.872 |             3.811 |                        31 → 9 of 576 |                     0 of 576 |
| Daylight anvil                    |                   3.382–3.395 |                    3.075–3.125 |             3.993 |                      185 → 54 of 576 |                     0 of 576 |
| Anvil with flash                  |                   3.344–3.400 |                    3.111–3.156 |             4.142 |                      194 → 76 of 576 |                     0 of 576 |

In the slowest grouped mixed frame, the view march and light-cache interval takes 2.839 ms of 3.811 ms. In the slowest grouped flash frame it takes 2.419 ms of 4.142 ms. The preparation interval in that flash frame takes 1.297 ms. The new dispatch reduces the regular shadow cost, while variation in view and cache work still accounts for much of the remaining peak.

#### Separating near-sun density from the ordered lighting resolve

Two native density probes and the collision's own extinction determine the short sunward optical column. A split shader keeps those three points and their original interval integration, then computes the finite-disc and scattering response from the result. The renderer still composites each collision in order and evaluates its own foreground atmosphere. The control calls both parts serially. Two group variants use disjoint sets of shaded strata, two or four per 32-ray group. They store three full-precision values per stratum in 12 KiB of group-shared memory and then shade the recorded collisions in order.

At 4K and step scale 0.8, the initial comparison preserves screen radiance, cloud transmission and depth in two captures each of mixed weather and the daylight anvil. In two 288-frame runs per arm on the RTX 4090, the two-wave version raises the mixed median from 2.660–2.681 to 3.114–3.116 ms. The four-wave version raises it from 2.662–2.739 to 3.547–3.576 ms. These controls use the staged view and grouped projection on both sides. The dynamic ray fallback leaves a second copy of the native density evaluator in the compiled resolve. Removing that copy under a dispatch-wide capacity bound reduces the mixed shader's DXBC temporary count from 91 to 61. This bound is based on the allocated record capacity rather than on an observed trace count.

#### Runtime integration of the full-precision staged trace

The performance weather view now uses the density gather and ordered lighting resolve with the grouped projected shadow. It stores two full-precision optical pairs when the weather profile map can supply an anvil. The column-only shader uses just the lower optical pair. Camera rays and both native near-sun probes use the same sampling positions as in the fused trace. The gather supplies the existing transmission, depth, motion and lightning outputs. The resolve supplies radiance before the existing reconstruction.

Record capacity comes from the original stratum budget and a conservative bound of one or two weather-shell intervals. An extra stratum per interval allows for GPU reciprocal rounding. A one-interval 4K view at step scale 0.8 uses 134.5 MiB for column weather or 197.8 MiB for both profiles. The buffers are allocated on demand and reused. Extremely fine or grazing views exceeding the 320 MiB scratch budget use the fused trace. Shader or texture allocation failure also uses the fused trace. Quality mode, the no-emitter shader, and the standalone profile specialization retain their existing dispatches.

The RTX 4090 replay uses native 4K, a 4 × 4 checkerboard, loaded weather maps and scripted motion. Both arms use the production grouped projection and the existing Reproject shader. Each row uses two 288-frame runs per arm in control, candidate, candidate, control order. The interval includes the cloud preparation, trace, atmosphere, reconstruction and reflection dispatches. The figures exclude resource creation, game scheduling and the final scene composite.

| Step scale 0.8 fixture          | Fused median (ms) | Staged median (ms) | Staged maximum (ms) | Frames over 3.5 ms, fused → staged |
| ------------------------------- | ----------------: | -----------------: | ------------------: | ---------------------------------: |
| Mixed deck and convection       |       3.154–3.223 |        2.922–3.005 |               4.016 |                    166 → 72 of 576 |
| Daylight anvil                  |       3.429–3.434 |        3.168–3.194 |               4.225 |                   269 → 135 of 576 |
| Anvil with flash                |       3.516–3.593 |        3.243–3.370 |               4.469 |                   307 → 220 of 576 |
| Sunward cumulus                 |       1.775–1.776 |        1.619–1.632 |               2.932 |                       0 → 0 of 576 |
| Deep convection below the cloud |       2.413–2.436 |        2.086–2.215 |               3.397 |                       0 → 0 of 576 |
| Fractus at grazing incidence    |       1.923–1.930 |        1.686–1.694 |               2.998 |                       1 → 0 of 576 |

The grazing pair reserves both intervals for column weather. The mixed fixture at step scale 0.5 reserves 304.5 MiB and changes the median from 4.208–4.225 ms to 3.854–3.882 ms. Its peak is 4.861 ms. At step scale 0.3 the same view takes the fused path in all replayed phases. Two checked frames of this fallback are identical.

Across 42 moving frames at step scale 0.8 and six checks at step scale 0.5, filtered cloud transmission and depth agree bit for bit. The largest signed four-pixel luminance difference is 0.079% relative RMS. In the sunward comparison all 2,348 covered solar-disc pixels retain zero transmission in each of two frames. The raw lightning buffers and both reconstruction histories agree bit for bit in six flash frames per atmosphere path. The integrated shaders and bindings are replayed by `runtime_weather_trace.py`.

## Finite solar chords and scattering toward the camera

Light reaching a point just inside a lit cloud face can have the same sunward optical depth as light in a thin detached fragment. A measurement down the solar ray distinguishes these points by the amount of water on the far side. The existing 180 m transport measurement also estimates how much water supports the first incoming flight. The main view uses these measurements and the view/light cosine for every weather-water species.

The current RGBA16F volume has 10 × 7 × 31 texels (16.95 KiB). Its first four slices retain the local calibration, the next sixteen hold the open and enclosed receiver responses, and the last eleven cover the solar chord at different phase angles. Ten sunward knots resolve both the illuminated skin and the shadowed interior. The receiver and chord share the same sunward coordinate. One evaluation of a solar depth uses three trilinear reads. The grid still traces eight directions.

For a final narrow-angle scatter the preceding radiance can enter the visible ray at any water collision along its outgoing leg. The shader transfers a bounded fraction of the intermediate orders, spatial diffuse radiance and light returning to the rim onto that leg. With camera-to-collision water optical depth `t` and a fraction `f`, the source multiplier is `1 - f + f t`. The opacity-weighted mean of `t` on a homogeneous opaque chord is one. On a thin chord it is smaller, reducing light that would otherwise appear on a nearly transparent silhouette. Three angular anchors for each fraction occupy spare texels in the first slice. The main view interpolates them once per ray. The existing segment integrator supplies the water depth at each collision.

The regional measurements use four-voxel tiles. A thin silhouette has mean opacity above 0.03 and at most 0.50. For mean opacity above 0.50, direct visibility divided by opacity below 0.01 defines shade and values from 0.01 to 0.20 define the transition. The shaded near and far selections use projected distance to directly illuminated cloud tiles. The spatial objective includes signed two- and four-voxel radiance differences, including gradients across those boundaries. A separate 4K measurement compares filtered log-luminance bands at the same camera position in both rendering modes.

Each reference region first averages linear radiance spatially within each independent photon batch. Its denominator is the median of those batch averages. Confidence intervals enclose the 95% bootstrap intervals of both the mean and the median. A region needs five tiles, relative reference half-width at most 10%, and agreement between the batch mean and median within 4.5%. The spatial gradient score subtracts estimated photon noise power and checks sensitivity to omitting individual batches. Bright features present across batches survive these operations.

### Fitting and reproducing the packed gains

The development set contains 280 combinations of density, material and illumination. The first 244 included a thin rim whose error became apparent when testing an earlier fit. Another twelve exposed large errors in the shadows of previously unseen volumes. These twelve entered development alongside 24 additional cases sampling cloud boundaries at different scales and light angles. The final sixteen combinations use eight further weather-map density crops, each under two incident directions. The three placements of any one volume share the same photon solution. Only the 2 km and 24 km placements enter fitting.

With the outgoing fractions and three later-order chord channels fixed, image radiance is linear in the twice-scattered gain and the four receiver gains. D3D11 measurements give their contribution to individual tiles and signed gradients. The fit first varies smooth functions of phase angle and optical depth. A second fit protects eight earlier shaded calibrations and both low-sun deep-cloud geometries. The final solve blends the two gain fields at the optical-depth nodes. It limits the regional change wherever the first fit was already accurate and gives priority to the earlier shaded regions inside those limits. The interpolation happens while baking the texture. Both rendering modes use the same coefficients.

For the final solve, the bundled measurement NPZ contains the endpoint `chord`, `receiver` and `outgoing` arrays, a `node_basis` mapping offline blend coefficients to gain changes, the regional `baseline` and `response`, a quadratic spatial and screen-detail objective (`normal`, `target`), and the regional bounds and weights. Each coefficient lies between zero and one. NumPy, SciPy and OSQP are required for refitting. The input DDS supplies the four local-only slices. Running this command from the repository root reproduces the production texture in the working directory.

```shell
python tools/cloud-ms-calibration/fit_chord_gain.py tools/cloud-ms-calibration/data/finite-solar-chord.npz "features/Physical Sky/Textures/PhysicalSky/CloudScatterGain.dds" CloudScatterGain.dds
```

The direct solar term averages transmission over all four disc samples. Multiple scattering uses one evaluation at the mean depth if all four samples span less than `0.04 * (1 + shallowestDepth)`. Otherwise the shader sorts the four depths into a shallow pair and a deep pair. It evaluates their two means if both pairs meet the same tolerance, or all four depths individually if either pair has a wider spread. This bounds the column spread over which the diffuse source is interpolated and preserves direct transmission at mixed lit/shaded disc edges.

In three 4K replays with identical gains, grouping the disc depths changed linear filtered luminance by 0.037% relative RMS in the wide performance view, 0.039% in wide quality and 0.020% in the ground storm. Against the previous renderer, the 2–8 px cloud-wall band retained 101.0% of its original signed projection in performance and 96.8% in quality, with correlations of 0.957 and 0.953. Its RMS amplitudes were 105.5% and 101.6%. The 8–32 px projections were 100.3% and 99.6%. These comparisons measure retention of fine structure in the existing scene. Agreement with PT structure is measured separately on the finite-volume crops.

At 4K on an RTX 4090, each of four runs per scene and mode interleaved the previous and current shader and atlas, with 168 frame pairs after warmup. Median paired changes across runs were −0.001 ms and +0.007 ms in the wide view (performance and quality), and +0.047 ms and −0.045 ms in the ground storm. The respective ranges of the four run medians were −0.301 to +0.621 ms, −0.176 to +0.338 ms, −0.324 to +0.220 ms, and −0.189 to +0.075 ms.

All seven 4K replays reproduced the previous raw transmittance. Both rendering modes gave zero through the obscured solar disc. In the quality wall the temporal filter changed transmission at 39,452 of 8,294,400 pixels, by at most 0.001465. Clear sky and disabled multiple scattering reproduced the previous frames. The unbound, four-slice and twenty-slice deep-cloud probes matched exactly. With the new atlas the local-only probe's mean absolute difference divided by mean baseline radiance was 0.000055%.

### Results with the packed atlas

The 296 cloud/material/light combinations give 888 D3D11 evaluations. The table counts regions passing the reference precision checks at 2 km. A ratio below 0.5 or above 2 counts as a factor-of-two miss. The whole-cloud count is 295 because one volume's reference failed the precision checks. The near/far comparison requires at least five tiles in each half of the shade.

| Region                                | Qualifying | Within ±20%, previous → current | Factor-of-two misses, previous → current |
| ------------------------------------- | ---------: | ------------------------------: | ---------------------------------------: |
| Whole cloud                           |        295 |                       239 → 243 |                                    0 → 0 |
| Shade                                 |        169 |                        94 → 106 |                                    1 → 0 |
| Shaded half farther from direct light |         87 |                         36 → 44 |                                   18 → 2 |
| Shaded half nearer direct light       |        137 |                         79 → 89 |                                    0 → 0 |
| Light/shade transition                |        242 |                       143 → 169 |                                   15 → 0 |
| Semitransparent silhouette            |        205 |                        98 → 142 |                                   37 → 2 |

At 11 km the counts outside the factor-of-two band fell from 20 to 3 in far shade and from 35 to 3 at silhouettes. At 24 km they fell from 23 to 1 and 33 to 1 respectively. No qualifying transition exceeded the band at any distance. At 2 km the median noise-corrected relative RMS error of signed gradients crossing the shade boundary fell from 0.554 to 0.447 on 168 cases.

In the final sixteen at 2 km, whole clouds within ±20% increased from 9 to 12, and transitions from 7 to 10 out of 15. Silhouettes within ±20% increased from 1 to 3 of 13, and their factor-of-two misses fell from 7 to 2. Whole shaded regions within ±20% fell from 4 to 2 of 8. In far shade, factor-of-two misses increased from 1 to 2 of 7. The median cross-boundary gradient error on ten qualifying cases fell from 0.938 to 0.889. The signed projection increased from 0.471 to 0.758. Thirteen of the final sixteen references received an additional 24 batches of 67,108,864 photons, selected by reference precision alone.

At 2 km the original 3 m rim's silhouette moved from 7.55 to 1.43 × PT. Two low-sun deep-cloud far sides moved from 0.432 to 0.804 and from 3.219 to 1.200. The grazing congestus shade moved from 1.095 to 1.243. These cases were available during fitting.

In the independent 45 m/voxel congestus crop, the low-sun far shade moved from 0.507 to 0.377 × PT, with a bootstrap interval of 0.371–0.384. It reached 0.377 at 11 km and 0.415 at 24 km. In an independent 4.5 m/voxel mediocris crop the second light direction produced a silhouette at 2.472 × PT (2.343–2.629), compared with 2.401 previously. Tracing photon histories separately found that 80.6% of the congestus far-side radiance came from orders 65 and higher. For 90.0% the net displacement from first to last collision exceeded 450 m transverse to the sun direction. In the mediocris silhouette, orders 2–4 supplied 66.6% and only 0.8% traveled more than 180 m transversely.

An offline test set the long-flight radius to the smaller of 24 reduced mean free paths and the material screening length, measured in the same units. It raised the independent congestus far side from 0.377 to 2.061 × PT, the calibration weather-map deep-convection far side from 1.200 to 3.403, and barely changed the mediocris silhouette. The retained shader uses the previous radius. The two failure cases need different information about incident light.

A linear minimax diagnostic on 2,190 development region measurements held the incoming light fields, outgoing fractions and three later-order chord channels fixed. Allowing the 1,794 twice-scattered and receiver gains to vary independently from zero to six, while dropping the smoothness, detail and anchor objectives, gave a minimum worst absolute deviation of 0.474 from unit PT ratio. Raising the gain cap to 24 gave 0.449. This limits the accuracy attainable by gain changes with these particular sources and coordinates.

## Earlier calibration with local escape at the receiving collision

Similar sunward optical depths occur at the edge of a small cloud and inside a deep tower. Their budgets for intermediate and diffuse orders can be very different. In the 3 m boundary crop, 87% of shaded reference radiance comes from orders 5–16. In the front-lit deep-tower crop, 78% comes from order 65 and above. The previous local diffuse term alone contributed about 66% and 43% of the respective predictions.

The main view now conditions the source mixture on the existing 180 m first-flight measurement. The marcher blends the integrated near segment with the point extinction estimate, in proportions 0.67 and 0.33, then converts it to reduced optical depth. The gain volume uses this value together with sunward depth, view/light cosine and opposite-column depth. These are continuous inputs shared by both quality modes and all water-cloud types.

The 4 × 4 × 20 RGBA16F texture starts with the four baseline slices described below. Each of the next two groups of eight slices spans sunward depth, near-flight depth and view/light cosine. Five of the seven angular intervals cover cosines from 1/3 to 1, where the forward lobe changes fastest. The two groups represent an open and an optically thick back side. The receiver interpolates between them with `behind / (1 + behind)`, where `behind` is the reduced optical depth beyond the collision.

The four channels scale intermediate orders, retained local diffuse light, the first transport flight (local reinjection plus short-range incident light), and the long-range return. In separate photon histories, orders above 64 supplied about half the shaded radiance in a grazing-light congestus and less than 1% in an absorbing cellular field. These fields need independent short- and long-range weights. Both projected fields already carry angular moments. The receiver projects the long-range moment onto the view direction and bounds it by the available incident radiance. The twice-scattered phase and its outgoing leg use the baseline calibration. The closure adds two trilinear reads per evaluated solar depth and 2 KiB of texels. Passes without the projected diffuse field use the baseline slab. The loader also accepts the original four-slice texture.

### Fitting the receiver response

Each manifest entry names its `matrix` NPZ, its `geometry` family and whether it is a rotated or rescaled `derived` volume. The fit uses independent photon-batch medians for whole and shaded regions. Each matrix stores those normalized baseline predictions in `y`, the region labels in `zones`, and their response to the active gain nodes in `X`. The node indices are in `ind`. The pair `H` and `rhs` holds the quadratic objective for spatial tile radiance and noise-weighted signed gradients at two scales. Both the camera-opacity weight and the interpolation weights apply at each collision before spatial binning. The tensor order is receiver state, source channel, angle, near depth, sun depth.

The wall measurement stores the linearized change in two signed log-luminance bands at 900 positions in a 4K replay (`band`), local relative luminance (`level`) and projection onto each original band (`projection`). A single convex quadratic fit balances those measurements, regional energy, tile and gradient residuals, and smoothness between adjacent nodes. Optional manifest entries `regionBounds` and `excludeRegions` specify offline constraints and omit unreliable regional energy estimates. Final validation replays both quality modes with the actual packed texture and the temporal colour filter.

The baker requires NumPy, SciPy and OSQP. It accepts a four- or twenty-slice baseline DDS and preserves its first four slices.

```shell
python tools/cloud-ms-calibration/fit_receiver_gain.py manifest.json wall.npz baseline.dds CloudScatterGain.dds
```

### Receiver validation

The fit used 212 density, material and illumination combinations at 2 and 24 km. Eight previously identified shaded cases had tighter offline bounds. Twelve further combinations from six volumes were reserved until the coefficients were fixed. The 11 km placement was excluded from fitting. All 672 evaluations use the packed half-float texture and D3D11. The three placements of a volume share its photon solution.

| Region at 2 km                    | Previous within ±20% | Receiver within ±20% | Previous outside 0.5–2 × PT | Receiver outside 0.5–2 × PT |
| --------------------------------- | -------------------: | -------------------: | --------------------------: | --------------------------: |
| Whole cloud, all 224              |                  187 |                  185 |                           0 |                           0 |
| Shade, all 134 qualifying regions |                   69 |                   74 |                          13 |                           0 |
| Whole cloud, final 12             |                   10 |                   11 |                           0 |                           0 |
| Shade, final 8 qualifying regions |                    6 |                    4 |                           2 |                           0 |

These ratios measure linear radiance from sunlight scattered at least twice. For each region the reference is the median of independent photon-batch spatial averages. One eight-tile shaded selection was too noisy for the regional counts even after 48 independent batches of 268,435,456 photons. Its relative bootstrap half-width was 14.1% and its mean and median differed by 5.6%. Across the twelve held-out cases the maxima were 4.9% and 2.2%.

Three further cases whose shaded bootstrap intervals touched 0.5 or 2 received 24 independent batches of 134,217,728 photons each after the texture was frozen. Across the 134 qualifying shaded regions the factor-of-two exceedance counts at 2, 11 and 24 km changed from 13, 13 and 16 to 0, 0 and 1. At 24 km one deep-cloud selection now measures 0.498 × PT (bootstrap interval 0.481–0.513).

At 2 km the 3 m/voxel side-lit rim moved from 2.29 to 0.82 × PT in shade. A front-lit deep tower went from 2.14 to 0.99 and a grazing-light congestus from 2.80 to 1.10. A different front-lit tower in the final twelve went from 2.11 to 1.12, but the same tower under a low sun fell from 0.84 to 0.60. The held-out side-lit boundary went from 2.27 to 1.73.

The optional `assess.py --split-shade` diagnostic separates near and far 4 × 4 tiles at the median image-plane distance from shaded tiles to a directly lit cloud tile. Each half needs at least five tiles. This uses extinction and direct visibility alone to define the masks. At 2 km, 103 near regions and 55 far regions passed the PT precision checks. The factor-of-two exceedances fell from five to zero on the near side and from 15 to 14 on the far side. In the held-out low-sun tower the 100 far tiles fell from 0.96 to 0.43 × PT, with a final bootstrap interval of 0.43–0.46.

In a separate four-fold stress test all light directions, placements and known scale/rotation variants of a geometry family were removed together. Re-fitting the frozen procedure and evaluating its linear response on the omitted families put 12 of 126 shaded region means outside the factor-of-two band at 2 km. The largest was 5.23 × PT on a rotated boundary crop when its entire family was omitted.

We also fixed the incident light fields and solved a linear minimax problem on 964 whole-cloud, shaded and split-region measurements at the two fitted distances. This diagnostic excluded all final twelve cases. Its linear predictions at the packed gains reproduced the D3D11 ratios to within 0.0043. With the production gain range of 0.02–5 and all smoothness and 4K detail constraints removed, the lowest possible worst absolute deviation from unit PT ratio in this matrix was 0.561. Allowing arbitrary nonnegative gains lowered it to 0.385. A factor-of-two range was feasible on the fit samples. A ±20% target across the benchmark requires more information about light transport than these fixed sources and receiver coordinates supply.

Two-voxel signed-gradient RMS error in the held-out set fell from 0.666 to 0.636 on 11 qualifying whole clouds and from 0.877 to 0.734 on six qualifying shaded regions. In the 4K cloud-wall replay the 2–8 px log-luminance band projected onto the previous renderer at 99.4% in performance mode and 100.5% in quality mode, with correlations of 0.954 and 0.953. Its amplitudes were 104.2% and 105.5%. The 8–32 px projections were 100.5% and 100.0%. These are same-camera detail comparisons. Matching PT detail is measured on the finite-volume crops.

Raw transmittance matched in seven full 4K replays. Filtered transmission in the quality wall changed at 28,969 of 8,294,400 pixels by at most 0.00147. The covered solar disc reached zero in both modes. Clear sky and disabled multiple scattering produced identical frames. Legacy, unbound and local-only lookup paths each reproduced the previous deep-convection probe. Four interleaved RTX 4090 timing runs per case gave median paired increases of 0.020 and 0.036 ms in the wide view and 0.038 and 0.142 ms in the ground storm (performance and quality). The ground-storm quality runs ranged from +0.076 to +0.222 ms.

## The two legs of a water-droplet scattering path

Consider a photon that scatters twice, with one nearly forward event and one broad deflection. In the forward-event limit the narrow scatter can occur anywhere along either the incoming solar leg or the outgoing camera leg. To first order their contributions are proportional to the water optical depths on those respective legs. The previous approximation assigned the solar depth to both orderings. In the main view we transfer 75% of the outgoing ordering to the measured camera depth. A shared material coefficient estimates this ordering from the HG mixture weight and broad Draine phase and bounds it by half the disc-integrated broad second order. The pure forward peak retains its disc visibility. Equal optical depths on the two legs recover the previous early-order response.

The sunlight query returns the coefficient of outgoing depth separately. This lets the marcher reuse the sun samples in a cloud interior while evaluating the outgoing term at each collision. Across a homogeneous interval of optical thickness `d`, the mean collision depth measured from the camera-facing endpoint is `1 - d / (exp(d) - 1)`. Integrating at this depth gives the exact segment average of the linear outgoing term for a constant sunward source. The marcher accumulates only the weather-water fraction of prior intervals. Parallel cubemap strata have no shared camera-depth prefix and retain the solar-column approximation for this ordering.

The projected volume also supplies light arriving from other parts of a cloud. For its long-range source let `u` be the sunward reduced depth and `b = sqrt(3 (1 - albedo) / transportExtinction)`. We use the following bounded correction at the emitting probe.

```text
base      = exp(-b u)
secondary = base - exp(-max(b, sqrt(b)) u)
source    = base + secondary / 3
```

This is a fitted approximation for light reaching a shaded emitter. The extra term vanishes at an illuminated boundary and in the pure-scattering limit. It adds at most one third of the base source. Both exponentials use the optical column already fetched by the long flight, adding one exponential per in-grid probe step. On development cases we also evaluated a second gather from neighbouring lit probes and stronger angular reconstructions from the stored first moment. Neither consistently improved the shaded regions across geometry families.

### Measuring where the light entered

Run the existing photon reference with `--path-history` to record which paths supply a visible region. `scatterOrders[batch, band, z, x]` contains radiance from orders 2–4, 5–16, 17–64 and 65 or higher. These disjoint bands sum to the multiple-scatter image. `lateralRadiance` contains the overlapping contributions with first-to-last collision displacement greater than 180 m and 450 m perpendicular to the original incident light direction. The distance thresholds are in `lateralBeyondMetres`. They measure net transverse displacement. A path can travel a long distance between collisions and still finish near its starting column. To obtain a regional fraction, sum the selected band's linear radiance inside the mask, divide by the total multiple-scattered radiance there, then take the median across independent photon batches.

`sourceDisplacementRadiance` bins each multiple-scatter contribution by the straight-line distance from its first sunlit collision to its final collision toward the camera. `lastFlightRadiance` bins the same contribution by the distance between its final two collisions. Each array uses the same layout as `scatterOrders`. The three values in `distanceEdgesMetres` (48, 192 and 768 m) give four half-open intervals, including the open-ended last interval. Either array sums over its four bands to the multiple-scatter image. These distances describe photon paths. A spatial feature can be much narrower than the distance over which it receives illumination.

For example, in a 16 m voxel export of a sunlit tower wall, about 64% of the solar multiple-scattered radiance in an opaque surface patch first scattered at least 192 m from its final collision. About 92% made its final flight within 48 m. In a fragment rim, about 4% originated at least 192 m away. In the shadow of a deep convective export this fraction exceeded 99%. Each fraction weights paths by their contribution to the measured region.

For a world-space lighting cache, solar irradiance and external solar visibility belong at the point where the direct beam first scatters. Sky and ground radiance supply directional boundary conditions. At a visible point, the local water density sets the interaction probability and the water phase function selects which directions contribute to the camera. A change in density near that point can alter the escape of light that has already crossed the cloud. A refined grid can take incoming directional radiance from its parent at the faces and solve transport through its own density. This counts each part of the path once.

A controlled external shadow with a 144 m penumbra crossed the same frozen tower. On 435 opaque rays with less than 2% local exposure to the projected beam, the reference retained 8.3% of its unoccluded solar radiance. Multiplying the combined scattered light by the local mask gave 0.009 times the shadow reference. Applying that mask to the beam injection before spatial transport gave 1.30 times the reference. The corresponding whole-wall ratios were 0.94 and 0.95. Whole-wall energy alone misses this error.

### Validation against the finite-cloud baseline

The frozen renderer was compared with the preceding gain-texture calibration on 109 combinations of density, illumination and material. Three placements reuse each reference. Eighteen lighting cases from nine further volumes were held out from tuning. They include six weather exports and three synthetic volumes. The table counts regions whose mean multiple-scattered solar radiance fell within ±20% of the reference.

| Placement and cases           | Whole cloud, previous → current | Shaded region, previous → current |
| ----------------------------- | ------------------------------: | --------------------------------: |
| 2 km, all                     |                 84/109 → 88/109 |                     30/59 → 28/59 |
| 11 km, all                    |                 85/109 → 88/109 |                     28/59 → 29/59 |
| 24 km, all                    |                 85/109 → 86/109 |                     30/59 → 32/59 |
| 2 km, eighteen held-out cases |                   15/18 → 15/18 |                       6/11 → 6/11 |

All comparisons use the same photon batches for the two versions. Two new references received 32 additional batches when their region mean and median differed by more than 4.5%. Six references then received a fresh 16 batches of 134–268 million photons each. These covered all regions with a relative bootstrap half-width greater than 10% and the two independent path-history checks with more than 10% disagreement. The maximum remaining mean–median difference was 4.4%. The higher precision changes some historical counts. Re-evaluated on the original 91 cases at 2 km, whole-cloud passes went from 69 to 73. Requiring the entire uncertainty interval inside ±20% on all 109 cases gives 74 to 80 whole clouds and 23 to 22 shaded regions.

At 2 km, median whole-cloud energy error fell from 9.7% to 8.6%, while median shaded error rose from 19.9% to 20.9%. The two-voxel signed-gradient error on 80 noise-qualified whole clouds fell from 0.634 to 0.617. For the 43 qualifying shaded regions it moved from 0.843 to 0.846. The 4K cloud-wall replay retained 95.9% of the preceding 2–8 px log-luminance contrast in performance mode and 95.7% in quality mode. The correlation of that band with the original detail was 0.9992 in both. An initial long-source coefficient of 0.45 retained only 94.4–94.6%. Isolating the outgoing-leg change alone retained at least 99.9% in each mode.

The production deep-convection crop at low sun rose from 72.9% to 78.2% of PT in shade. In that region 72% of the reference radiance came from paths displaced laterally by more than 180 m. A 3 m/voxel side-lit boundary remained at 229% of PT. Only 0.5% of its reference radiance travelled that far laterally, and 87% came from 5–16 scattering events. The held-out front-lit synthetic tower overlit its shaded flank, rising from 209% to 214% of PT. There 84% came from paths with more than 180 m transverse displacement and 78% from at least 65 scattering events. A uniform change to the long-range source affects both deep clouds in the same direction even though their errors have opposite signs.

Raw transmittance matched the preceding shader in all seven main-view replays. Quality mode uses a common colour and transmission weight to clip history. Filtered transmission changed at 7,437 of 8,294,400 pixels in the quality cloud-wall replay, by at most 0.00147. The other six filtered transmission images matched exactly. The covered solar disc reached zero in both modes, and the clear-sky and MS-disabled frames were identical. Four interleaved 4K D3D11 timing runs on an RTX 4090 measured median paired differences of +0.002 ms / +0.006 ms in the wide view and +0.002 ms / −0.034 ms in the ground storm (performance / quality). The four storm quality runs ranged from −0.084 to +0.082 ms.

## Baseline finite-cloud correction (first slab)

The local and projected sources described below supply the base radiance. A shared 4 × 4 × 4 trilinear texture adjusts their mixture at each scattering sample. Its axes are sunward reduced optical depth, the reduced optical depth behind the collision within the existing boundary probe, and the cosine between the view ray and the light. Each depth uses the coordinate `u / (1 + u)`. The four channels scale the early orders, intermediate plus retained local source, shadowed spatial source, and incoming spatial light at the illuminated boundary. The boundary contribution excludes locally reinjected light already present in the other terms. The fit uses the same texture for every weather type, camera distance and quality mode.

The underlying first flight, long-range field and phase functions still determine the shape of the transport response. The texture costs 512 bytes of texels and one trilinear lookup per evaluated solar depth when multiple scattering is active. Narrow-disc integration can evaluate four depths. RGB stores the change from unit gain and alpha stores the boundary contribution's absolute gain. A zero SRV returns the previous response. The light's directional weight fades the angular correction through a caster transition. The direct solar beam retains its separate Beer–Lambert transmission.

### Fitting and reproducing the correction

We fitted 54 combinations of density, material and illumination at 2 and 11 km. They include shallow and deep cumulus, stratiform and cellular fields, disconnected lobes and a 3 m/voxel boundary crop. Each case contributes linear whole-cloud radiance, shaded radiance, spatial tile residuals and signed differences on two length scales. A neighbour penalty smooths gains across the lattice. All placements and light angles of a geometry family stay together for transfer calibration. The synthetic thermal at four different sizes belongs to one family. A separate same-exposure 4K cloud-wall constraint uses the projection of two log-luminance bands onto their previous spatial gradients. It limits loss of existing detail where a same-camera PT frame is unavailable.

The final calibration keeps 61.8% of the fitted correction. For each of 11 excluded geometry families we evaluated the continuum between the base response and the prediction trained on the other ten families. The selected fraction minimizes the average validation loss relative to each family's base loss. A dedicated validation set of seven additional production crops exposed the need for this step. A final set of twelve lighting cases was kept out of these decisions.

The input manifest lists `basis`, `masks`, `references`, `geometry` and `train` per placement. The first NPZ stores `B[7, height/2, width/2, 64]`. At each opacity stratum multiply its source by its camera integration weight and the eight trilinear weights. Accumulate into the surrounding lattice nodes and average each 2 × 2 image tile. In source order the seven terms are early, intermediate, retained local, short and long spatial transport in shadow, and short and long incident light on the lit boundary. Index nodes as `x + 4*y + 16*z`. Masks store native-resolution camera opacity `op` and opacity-weighted direct visibility `visibility`. References are independent, equal-photon-count batches of the same volume, material, light and camera.

`--wall-measurement` accepts an NPZ with baseline band projections `start`, desired lower bounds `minimum`, angular nodes `active` and a matrix `design`. Columns measure the change in each projection per fractional gain change at one active angle, source channel and sun-depth node. Each perturbation scales all four opposite-depth nodes together. The two active angular nodes were determined by perturbing the spatial source in the actual camera. The production fit used a 10% measurement step and 0.95 lower bounds before the transfer calibration.

```shell
python tools/cloud-ms-calibration/fit_scatter_gain.py broad-manifest.json CloudScatterGain.dds --wall-measurement wall-objective.npz --save-cross-validation held-family.npz
python tools/cloud-ms-calibration/assess.py scene-ref.npz predicted-ms.npy scores.json --extra-reference independent-batches.npz
```

### Interpreting the comparison

The reference is sunlight scattered at least twice by liquid water in a finite homogeneous-material cloud volume. The projected grid and scattering response run in D3D11. Camera strata and input optical columns come from the common density field at higher precision than the gameplay march. The 4K replays separately exercise the full production path.

For energy, average all pixels of a selected region in each independent photon batch, then take the median across batches. This retains narrow highlights that recur at the same location. The report also gives the ordinary photon mean and an approximate interval spanning the 2.5% and 97.5% bootstrap bounds of both estimators (4,096 whole-batch resamples). These are marginal, finite-sample intervals. Resampling pixels would overstate the number of independent observations. Whole-cloud tiles have average opacity above 0.15. Shaded tiles have opacity above 0.5 and opacity-weighted direct transmission below 1% of opacity. Counts require at least five 4 × 4 tiles. Smaller regions remain in the per-case report.

For detail, compare adjacent horizontal and vertical radiance differences on 1-, 2- and 4-voxel grids. Subtract the independently estimated Monte Carlo variance from both squared reference contrast and squared residual. Reversing the sign of a bright edge therefore incurs error even at exactly the right contrast and mean radiance. Each result includes the estimated noise, signed projection and a leave-one-batch-out sensitivity range. These metrics have coarser physical resolution in kilometre-scale exports. Only the dedicated boundary crop samples at 3 m per voxel.

### Results against independent photon batches

The benchmark contains 91 density, illumination and material combinations at three distances. The final twelve cases use three production cumulus fields with different weather-map seeds and three new synthetic density fields, each under two lights. The 37 cases outside the fit include historical model-selection cases and the seven additional crops. Only the final twelve were excluded from all design decisions.

| 2 km selection                                             | Whole cloud within ±20%, previous → fitted | Shaded region within ±20%, previous → fitted |
| ---------------------------------------------------------- | -----------------------------------------: | -------------------------------------------: |
| All cases                                                  |                              59/91 → 70/91 |                                16/48 → 24/48 |
| Outside coefficient fitting                                |                              23/37 → 23/37 |                                  9/20 → 8/20 |
| Final twelve                                               |                                5/12 → 6/12 |                                    5/9 → 4/9 |
| All cases with the entire uncertainty interval inside ±20% |                              56/91 → 62/91 |                                13/48 → 16/48 |

At 11 km, 70/91 whole clouds and 22/48 shaded regions met the point target. At 24 km these counts were 73/91 and 23/48. Different placements reuse the same PT solution. The median absolute whole-cloud energy error across all cases at 2 km fell from 13.2% to 9.7%. In the final twelve it fell from 21.3% to 17.7%, while the shaded median rose from 10.6% to 27.4%. A new side-lit shallow cumulus still reached 1.63 times the PT whole-cloud radiance. The 3 m side-lit boundary crop improved from 4.43 to 2.40 times PT in shadow. These misses are larger than the measured sampling uncertainty.

Six initially sensitive references received additional independent equal-size batches during development. Once the model was frozen, a 4.5% discrepancy between the batch median and the raw photon mean in any qualifying region triggered 32 further batches for six cases. Three small regions still exceeded 10%. For those three, the final scores use a fresh independent run of 16 batches at 268,435,456 photons per batch. The sparse oblique fragments of the small and tall cumulus fields went from apparently passing to 75.4% and 78.7% of PT. The widest remaining mean–median discrepancy across all qualifying regions was 3.7%. The recorded runs preserve the raw photon means.

The gradient summary requires a Monte Carlo noise-to-signal RMS ratio at most one and at most 0.20 change across the leave-one-batch-out error range. At two voxels 65 whole-cloud cases qualified. Their median relative signed-gradient RMS error fell from 0.710 to 0.627. For the eight qualifying final cases it fell from 0.763 to 0.681. Their median contrast ratio rose from 0.822 to 0.836. At four voxels all twelve final cases qualified and median error fell from 0.631 to 0.584. These residuals still exceed 20%.

In the 4K cloud wall, 2–8 px contrast amplitude relative to the previous renderer was 100.8% in performance mode and 99.7% in quality mode. Signed projections onto the old band were 96.8% and 95.1%. The raw sun transmission matched in all seven frame comparisons. The covered solar disc remained at zero in both modes. On an RTX 4090 the median paired total-GPU-time differences across four replay runs were +0.018 ms and +0.003 ms for the wide camera, and +0.079 ms and +0.193 ms for the ground storm, in performance and quality modes respectively. These are offline D3D11 timings.

## Projected solar transport

A sunward optical depth measures direct visibility. On the lee side of a deep cloud the camera also receives photons that entered a different part of the cloud. In three shaded selections, photon histories longer than 64 droplet collisions supplied about 54–61% of the multiple-scattered solar radiance. This motivates transporting a smooth source through the existing weather light volume. The density field, the direct solar beam and the sky illumination keep their own integration paths.

The angular table now contains the two-scattering phase of the water-droplet mixture and a four-scattering phase conditional on at least one broad event. For a normalized zonal phase, independent scattering raises each Legendre moment to the power of the order. The pure narrow HG component convolves analytically. For paths with a broad Draine event the table expands the residual through degree 32. Each degree is averaged over the solid angle of the actual sun or moon. The four-scattering term groups intermediate orders in the fit, while the sharp forward contribution comes from the two-scattering term. The table is rebuilt alongside the existing disc phases.

For local solar depth `t`, reduced extinction ratio `r = 1 − wg`, and reduced scattering albedo `a = 1 − (1 − w)/r`, the view uses the early and intermediate depth profiles below with amplitudes **1.18** and **17.1**. The local diffuse amplitude is **2.26**. In shadow, the weight of the spatial estimate rises from zero to `a` across reduced sun depths 0.75–3, with a fade at the grid boundary. Sunward depth and the cloud chord still resolve the lit skin along the view ray. Both quality modes use the same source.

At each cache cell, eight cube diagonals integrate through the surrounding medium. The ray parameter `u` accumulates reduced optical thickness, so a gap in the cloud carries incoming light across the gap without creating energy. The first radial kernel has survival `exp(−u)` and its cached integral starts 180 m from the cell. The second starts at the cell and has survival `(1 + u/24) exp(−u/24)`, the radial profile of a screened diffusion kernel. The radius of 24 reduced mean free paths is an empirical scale for the long-path contribution. Across each segment the decrease in survival weights the light arriving from that segment. The respective source terms are

```text
short = 2.09  R a   exp(-r t)
long  = 5.0  R a²  exp(-sqrt(3 (1-w) r) t)
```

Here `t` is evaluated at the remote sample and `R` is the reduced-medium reflectance given below. The extra survival factors account approximately for absorption during a first and a repeated scattering. The coefficients and the two kernel lengths are an approximation to finite-cloud transport. For each kernel the cache stores mean radiance and its first directional moment in RGBA16F. Each half of a 128 × 64 × 24 texture holds one 64 × 64 × 24 field. Two trilinear lookups supply both fields for all solar-disc taps at a view sample. Filling two altitude slices per frame cycles the field in 12 frames. A new projection gets a complete field before shading. The cache uses 1.5 MiB and the three additional angular-table rows use 96 KiB.

The last part of a short flight crosses the receiving cloud lobe. The view estimates its reduced thickness from the native extinction at the collision (33%) and the first 180 m of the existing sunward integration (67%). This single directional column approximates an angular average. A reflection pass with the spatial field available uses the point estimate alone. Given near-segment transmission `T`, the incident short-flight estimate is

```text
J_short = T × J_beyond_180m + (1 − T) × 2.09 R a exp(−r t_local)
```

The local term uses the resolved solar depth for each disc tap. This lets the receiving lobe shadow light from its surroundings without additional density probes. The long component remains shared across the volume.

## Projected calibration and validation

The spatial fit uses the same PT references as the sun-column study plus six additional lighting and geometry cases. Twenty-eight cases at two horizontal placements supplied calibration data. The third placement and the other 23 cases were excluded from coefficient fitting. Some evaluation cases informed model selection, including the absorption law. The six additional cases include a broken bank under grazing and oblique illumination, another light direction on a deep-convection export, a more absorbing cloud tower and two views close to the solar axis.

The offline comparison projects finite cloud boxes into the runtime 224 × 224 × 32 solar grid. It seeds the input columns by traversing the same piecewise-constant extinction used by PT. The transport dispatch uses its production D3D11 projection and coarse samples. Camera integration uses equal-opacity strata, exact sun and back columns, and the exact near sunward segment so errors in the view march and its direct shadow map do not confound the multiple-scattering comparison. Horizontal placements of 2, 11 and 24 km refer to the near Y face of each box relative to the projection centre. These are separate evaluations of the same references. Four further rotated-field/light combinations take the comparison to 55 cases. The last two were traced after locking the relief calibration.

For the projected fit each NPZ contains `basis[5,height,width]` in linear radiance per unit amplitude, `multiple` from the PT batches, `opacity`, and `direct_visibility` equal to opacity times the mean direct transmission at the visible samples. The five basis images are early, intermediate, local diffuse after blending, short-range transport and long-range transport. The manifest contains a filename, a geometry group and a training flag per placement. Geometry and case normalization follow the sun-column fit. Dark tiles with opacity above 0.5 and mean direct transmission below 1% carry an additional relative-residual weight of 0.6 where at least eight such tiles exist.

```shell
python tools/cloud-ms-calibration/fit_projected.py projected-manifest.json projected-fit.json --max-long-gain 5
```

The previous spatial fit used a single combined field and fit all five amplitudes by nonnegative least squares. For the split field, the local and first-flight gains stay fixed. The remaining gain minimizes geometry-balanced absolute linear radiance error, with dark tiles included at the same relative weight of 0.6. Training alone gives 6.77. We selected 5.0 using an additional same-exposure 4K replay. At that gain the opaque wall retains about 90% of the older sun-column model's log-luminance contrast in both the 2–8 px and 8–32 px bands. This visual constraint informed model selection and the replay has no same-camera PT.

| Measurement                                                   | Previous combined field | Split field |
| ------------------------------------------------------------- | ----------------------: | ----------: |
| Cumulus wall, 2–8 px log-luminance RMS (performance mode, 4K) |                  0.0604 |      0.0714 |
| Cumulus wall, 8–32 px (performance mode)                      |                  0.1842 |      0.2056 |
| Cumulus wall, 32–128 px (performance mode)                    |                  0.6335 |      0.6268 |
| Cumulus wall, 2–8 px (quality mode, 4K)                       |                  0.0669 |      0.0756 |
| Cumulus wall, 8–32 px (quality mode)                          |                  0.1870 |      0.2060 |
| Cumulus wall, 32–128 px (quality mode)                        |                  0.6321 |      0.6264 |
| Side-lit synthetic tower, shaded radiance / PT                |                    2.25 |        1.72 |
| Deep convection seed 1763, shaded radiance / PT               |                    0.78 |        0.65 |
| Low sun seed 5947, shaded radiance / PT                       |                    0.69 |        0.62 |
| Post-lock rotated deep cloud, shaded radiance / PT            |                    0.76 |        0.66 |

The replay rows measure a fixed 4K camera in a separate test. At a 2 km box placement, mean whole-cloud normalized MAE over 55 PT cases rose from 0.297 to 0.302. At 24 km it moved from 0.304 to 0.303. Across the 28 cases with at least five shaded tiles the corresponding errors were 0.561 to 0.577 at 2 km and 0.666 to 0.610 at 24 km. The method restores small-scale contrast in the production view. Absolute radiance on deep shaded faces still depends appreciably on geometry and projection.

In matched 4K D3D11 replays on an RTX 4090, 192 interleaved pairs per scene gave final-binary median total cloud-time changes of +0.110 ms for cumulus and +0.185 ms for a storm in performance mode. The quality-mode changes were +0.273 and −0.075 ms respectively. Run-to-run differences were large, especially in the performance-mode storm (−0.654 and +0.310 ms across the two runs). These measurements give limited precision for the end-to-end cost. In a separate storm replay, updating all 24 slices instead of two added 0.086 ms to the shared lighting pass. Raw transmittance matched the previous spatial fit in all seven image checks. In the quality replay the largest change in temporally filtered transmittance was 0.00098. The sampled obscured solar disc had zero transmission in both modes.

## Sun-column baseline

Let `t` be the optical depth toward the sun at a view sample, `w` the single scattering albedo, `g` the mean cosine of the HG–Draine droplet phase, and `r = 1 − wg`. A second sample from the existing solar volume, taken behind the point along the same line, gives the sunward depth `T` across more of the cloud. The offset is bounded by the cloud shell and by `boundaryWidth / r` metres. The local model uses the larger of the two depths to tolerate disagreement between the near march and the coarse volume. At the volume's horizontal edge the offset sample blends into a local extinction estimate.

With the phase functions expressed per steradian, the three contributions to the solar multiple-scattering source per unit opacity are

```text
u = r t
R = (1 − sqrt((1 − w)/r)) / (1 + sqrt((1 − w)/r))

early        = 1.26 w² P₂(μ) t exp(−0.84 t)
intermediate = 13.6 w⁴ HG(μ, g⁴) u² exp(−3.54 u)
diffuse      = 2.33 w² R/(4π) [1 − exp(−0.80 r T)]²
               × exp(−sqrt(3 (1 − w) r) t) / (1 + 0.32 u)
```

`P₂` approximates two scatterings of the droplet mixture. The narrow HG component convolves exactly with itself to HG with parameter `g_peak²`. The mixed term retains the broad Draine lobe, and the broad–broad term uses its first moment. The runtime uses the existing disc-integrated phase for the narrow solar peak. The intermediate and diffuse terms group later scattering orders. Their fitted amplitudes and depth curves are empirical. The diffuse term uses the reduced medium's semi-infinite reflectance and diffusion attenuation. Colour and absolute solar irradiance enter through the existing lighting path.

## Reproducing the sun-column fit

The reference needs Python, NumPy and a CUDA-compatible CuPy installation with NVRTC. The fit needs NumPy and SciPy. CUDA is used offline only.

1. Save a cubic, piecewise-constant density field to an NPZ with `water[z,y,x]`, `step` in metres per cell and `peak` in inverse metres. A voxel's optical thickness is their product. Vacuum surrounds the volume. An orthographic camera on the negative Y face looks along positive Y.
2. Run the reference for each sun direction, scale and material. The direction points toward the light. The default boundary width is 100 m. It affects the inputs recorded for the fitted model only. The Monte Carlo solution uses the actual extinction and scattering phase throughout the entire box.
3. List the result files in a JSON array. Each entry contains the reference filename, a geometry group and a training flag, for example `{"file":"tower-side.npz","geometry":"tower","train":true}`. Set the flag to false for evaluation cases. Paths are relative to the manifest.

```shell
python tools/cloud-ms-calibration/reference.py tower.npz tower-side.npz --sun 0.66 -0.04 0.75 --batches 8 --photons-per-batch 67108864 --samples 64
python tools/cloud-ms-calibration/fit.py manifest.json fit.json
```

The reference launches photons proportional to the projected area of the box under a unit directional irradiance. Each scattering connects to the camera with exact piecewise-constant transmittance and the normalized HG–Draine phase. Draine rejection sampling uses its HG factor as the proposal. Russian roulette preserves expected path weight. Independent batches record first scattering and all higher orders separately. The optional `--sky` mode uses unit incident radiance over the upper hemisphere and is excluded from the solar fit.

The approximation integrates at stratified fractions of camera opacity on the same grid. Training minimizes squared linear radiance residuals on 4 × 4 pixel tiles whose mean opacity exceeds 0.15. Each scene is normalized by its mean reference multiple scattering, and each geometry receives equal weight across its lighting directions. Logarithmic optical-depth bins accelerate optimization. The reported error evaluates the unbinned depths. Normalized MAE is the mean absolute tile error divided by the reference mean.

## Results of the sun-column fit

The study includes connected synthetic thermals and finite density exports from the production weather shader. Synthetic cubes span 180 m to 3.2 km. The wider weather samples cover up to 9.2 km and taper the cut horizontal boundaries into vacuum. Two additional light directions use a 384 m fragment at 3 m per voxel, tapered on all cut faces. These exports reproduce a section of the weather field. Exact columns used for fitting have higher spatial precision than the runtime light volume.

The coefficients were fitted on 26 solar cases. Across 45 cases the median normalized tile MAE changed from 0.819 to 0.279. Forty-two cases improved. After fixing the coefficients, seeds 1763 and 26111 supplied four evaluations and two additional density exports were traced to check the shaded side. Values below give the mean multiple-scattered radiance divided by its path-traced reference, using the rounded shader coefficients and a 100 m boundary width.

| Density export and lighting                               | Previous | Fitted |
| --------------------------------------------------------- | -------: | -----: |
| Large synthetic tower, backlit                            |     0.11 |   0.83 |
| Shallow cumulus, new seed 1763                            |     0.42 |   0.63 |
| Deep convection, new seed 1763                            |     2.61 |   0.89 |
| Cumulus boundary at 3 m per cell, backlit, new seed 26111 |     0.34 |   0.87 |
| Same boundary, side-lit                                   |     4.88 |   1.52 |

Across these 45 cases the path-traced first-scatter image integral agreed with a separate direct integration to within 0.66%. The median relative standard error of mean multiple-scattered radiance was 0.59% across cases. This precision applies to a scene average. Individual reference pixels are noisier. A separate optical-similarity control enlarged a cloud tenfold while reducing extinction tenfold. Identical photon sequences produced the same reference, while the fitted mean changed from 94.4% to 94.0% of reference.

## Shaded faces in the sun-column fit

The fit tool also reports tiles with mean camera opacity above 0.5 and opacity-weighted direct solar transmission below 0.01. This selection is independent of the prediction. In the deep-convection export for seed 1763 the overall mean reached 89% of reference, but the shaded selection reached only 38% (17 tiles). Another deep-convection export at low sun reached 57% (seed 5947, 155 tiles). The backlit view toward the sun reached 46% (177 tiles). The corresponding ratios in the previous calibration were 24%, 16% and 11%. The shaded flank of the side-lit synthetic tower reached 327% (45 tiles).

An offline comparison replaced part of the diffuse source in deep shadows with a weighted average from four transverse solar columns. In the longer-range version the shaded result for seed 1763 rose from 38% to 55%, while a low-sun case fell from 66% to 58% and the backlit synthetic tower fell from 102% to 75%. Those transverse lookups were excluded from the sun-column baseline.

Diffuse transport can enter from directions away from the sun line. A single sun line cannot resolve that angular distribution or tell whether two cloud lobes along a coarse column are connected. This limits local contrast accuracy, particularly on small side-lit clouds. A fixed physical probe range also allows some scale dependence at identical optical thickness. Environment lighting, terrain illumination and scattering in ice, ash and local voxel materials have separate sources.
