# Native Antigravity A1 playback

In Threshold XR, choose **Open Video…** in the Threshold Home panel or drop the original `.insv` on that panel while Home is connected. In the headset, open **Video → Files**. In the standalone Shell, use **File → Open Video…** (⌘O) or drop the recording on the desktop status window. Playback uses the existing OpenXR session, volume and seeking controls. Recenter establishes a level heading from both predicted eye orientations. The right stick adjusts playback orientation.

The first supported layout is a single Antigravity A1 file with two square HEVC tracks and valid embedded lens calibration. The original name is optional. Lens order comes from metadata field 80, with the first video track used as lens 0 when the field is absent. Split `_00_`/`_10_` companions, packed proxies, recordings trimmed by the camera app, and other camera models are outside the current playback support. The inspector can still list metadata for other recordings that have a valid trailer.

When A1 motion metadata is usable, playback starts in **Horizon** mode. **Off** shows the camera's recorded tilt, **Stabilized** follows the drone's orientation with a 1.5-second smoothing time constant, and **Direction Lock** holds the initial heading and horizon. **Show Seam** highlights the overlap in orange. Motion correction rotates the sampled imagery in recording space. The headset continues to track its own orientation. Recenter and manual view orientation apply in every mode.

## Implementation

| Layer | Implementation |
| --- | --- |
| Container | AVFoundation enumerates and reads compressed media tracks. An independent random-access reader handles indexed and contiguous V3 trailers, bounded protobuf fields, and raw record byte ranges. Indexed records may be padded. No assumption about 128 KiB or 256 KiB alignment is needed. |
| Camera information | Embedded legacy, polynomial and unified Mei calibration layouts are parsed into separate lens parameters. The v3 Mei calibration (fields 54 and 56) is used when present, because Insta360 Studio projects with it; the v2 polynomial and v1 equidistant layouts are fallbacks. Mei draws up to five radial terms (three on the A1) and the first tangential pair. Other original and current calibration fields remain accessible in the info record. |
| Decode and timing | VideoToolbox requires hardware acceleration. The A1 can carry profile zero in its `hvcC` header. The decoder configuration is repaired from the SPS and the compressed samples are associated with the repaired description while sharing their original block buffers. The decoder queue aligns lens presentation timestamps within 45% of a frame, capped at 12 ms. Older unmatched lens frames and pairs superseded during catch-up are dropped. |
| Clock | An audio-only AVPlayer composition drives the clock when audio is present. Silent clips use a monotonic host clock. A new seek generation releases and rebuilds the two readers, starts from preceding sync samples and clears the displayed pair. When video falls behind, the clock holds while the decoder catches up. |
| Textures | An IOSurface-backed CVPixelBuffer per lens feeds Metal luma and interleaved chroma views. The shader expands full or video range and converts the YCbCr matrix, transfer and primaries before blending in linear light. Output targets SDR. HLG and PQ have an SDR rolloff. |
| Projection | Each eye draws a full-screen triangle directly into its existing swapchain slice. The shader builds rays from that eye's FOV and predicted orientation. Both eyes sample from a shared virtual centre. No OpenXR eye translations enter projection. Overlap weights combine calibrated lens angle and valid image area. A small GPU pass samples 64 seam directions once per pair and estimates a bounded, smoothed luminance match. |
| Motion | A1 raw 20-byte IMU samples have capture-clock timestamps in microseconds and offset-binary sensor channels. The measured A1 sensor-to-body axes are `(-z, -x, y)`. Integration uses gyroscope rate, bias estimation from the calmest half-second, gravity correction, the recorded gyro offset subtracted from IMU timestamps, and quaternion interpolation. Orientation is sampled at mid-exposure when a matching exposure exists. The track PTS clock remains usable when the exposure timeline is incomplete. |
| Telemetry | GPS and unknown payloads can be read through the original file's `INSVRecord` byte ranges. The capture origin, rolling-shutter duration, gyro offset and raw records remain accessible for reconstruction. Drone-specific attitude, altitude and other unclassified payloads have not been assigned a schema. |

The native path uses Apple frameworks. The current movie demuxer exposes both video tracks on the tested A1 originals. Other firmware may require reading ISO BMFF sample tables directly while keeping the VideoToolbox interface. Sample pairing is qualified for the A1 recordings' non-reordered HEVC. Reordered streams, unusual edit lists, additional sensors and track changes need their own samples. The stitch does not yet apply a camera-specific drone mask, resolve nearby parallax, or correct rolling shutter. Sustained acceleration can bias the gravity estimate. The observed 21.274 ms sensor readout is available in the trailer for subsequent testing.

## Diagnostic commands

Use the usual Threshold XR build with the local SwiftXR dependency and OpenXR loader. These commands run without creating an OpenXR session.

```sh
swift run swiftxr-shell --inspect-insv /path/to/original.insv
swift run swiftxr-shell --preview-insv /path/to/original.insv /tmp/a1.png 10 viewport
swift run swiftxr-shell --preview-insv /path/to/original.insv /tmp/a1-seam.png 10 seam
THRESHOLD_INSV_DIAGNOSTICS=1 swift run swiftxr-shell --benchmark-insv /path/to/original.insv 60
swift test --filter INSVTests
```

`THRESHOLD_INSV_CALIBRATION=legacy` or `polynomial` selects an older lens model for comparison; the default is `mei`.

Two export commands write raw frames for offline analysis. Each record is the presentation time as a little-endian Float64 followed by BGRA rows:

```sh
# Every frame as a camera-fixed equirectangular panorama, e.g. at DA360's 1036 × 518 input
swift run -c release swiftxr-shell --export-da360-insv /path/to/original.insv /tmp/a1.bgra 1036 518
# COUNT frames from FIRST-FRAME at 1920 × 960: the blend, then each lens alone
swift run -c release swiftxr-shell --preview-insv /path/to/original.insv /tmp/pairs.bgra FIRST-FRAME lens-pairs COUNT
```

The panorama export uses the same camera-fixed atlas as the depth sidecar, so its frames can feed a panoramic depth model directly.

Preview modes are `viewport`, `panorama` (default), `seam`, and `off`. The preview path renders the same shader into a Metal target and reads back only the final PNG. The decode benchmark runs against the playback clock and reports distinct presented pairs and dropped frames. Decode fps is calculated over time spent in each track's VideoToolbox decode calls. It excludes input I/O, headset rendering and pacing.

In immersive playback, set `THRESHOLD_INSV_DIAGNOSTICS=1` in the Shell's launch environment for periodic CPU use, peak RSS, thermal state, decoded and dropped lens frames, pair skew, per-pair texture view counts, Metal command-buffer execution time, OpenXR frame time including its wait, and skipped predicted display periods. Skipped predictions are an application-side indicator. Confirm compositor deadlines with Monado's runtime metrics.

## Measurements and coverage

Desktop measurements were taken on Apple M5. Files were read from temporary local storage. The footage came from [Antigravity's public contest samples](https://drive.google.com/drive/folders/1i3AQe8V2mjEYg8FXYBrAmgNChEwODURr), and the 76.84-second original is also described in [Rodrigo Polo's analysis](https://rodrigopolo.com/2026/03/04/antigravity-a1-footage-analysis/).

| Test | Observed result |
| --- | --- |
| 76.84 s A1 landscape/flight clip | Two 3840 × 3840 HEVC Main tracks, 29.97 fps, 8-bit full-range BT.709, no audio. Hardware decode on both tracks. 2,303 distinct pairs delivered in 76.84 s with zero skipped pairs or measured lens skew. VideoToolbox call throughput was 159.6 and 168.2 fps per track. The decode-only process peaked at 67.0 MiB RSS, excluding memory attributed separately to system services and IOSurfaces. |
| 39.47 s A1 flight clip | Same lens dimensions, bit depth and frame rate. A paused seek to 20 s rendered the viewport at PTS 19.986633 s with zero measured lens skew. The 1280 × 720 Metal pass including seam gain measurement took 1.54 ms in this one-shot preview. |
| End seek on the first A1 clip | Seeking to 76.843433 s rendered the final pair at PTS 76.810067 s. The 1920 × 960 panorama with seam overlay and gain measurement took 3.11 ms in a one-shot preview. |
| Generated 512 × 512 per-lens HEVC Main 10 + AAC | Both hardware decoders opened. An audio-clocked 2.8 s run delivered 84 pairs with zero skipped pairs inside the presented span. |

Desktop images were checked for calibration coverage, the horizon and visible distant-landscape stitching. The two real inputs cover the same camera mode. A comparison with the pinned GyroView inspector agreed on the container boundaries, record locations, calibration choice and lens order. The integrated gravity direction at track times 0, 5, 10, 15, 20, 25, 30, 35 and 39 s differed from GyroView by at most 0.032° across the two clips. That comparison isolates quaternion integration at the same times, before exposure and row correction.

Rendered comparisons against GyroView and Antigravity Studio, additional original modes, tripod and close-seam footage, deliberate rapid banking and vertical motion, long thermal runs, and PSVR2 at 90/120 Hz remain open. The desktop times are single-output values. They do not establish a headset refresh rate.

## Experimental desktop stereo preview

`--stereo-preview-insv` exports a left/right side-by-side PNG of one perspective view. It takes an explicit Core ML model path. The verified model is Apple's Apache-2.0 [Depth Anything V2 Small Float16 package at revision `cfef6f6f2a70783dedc0bfae40cecbc2052285d3`](https://huggingface.co/apple/coreml-depth-anything-v2-small/tree/cfef6f6f2a70783dedc0bfae40cecbc2052285d3/DepthAnythingV2SmallF16.mlpackage). Model weights are supplied separately.

```sh
swift run swiftxr-shell --stereo-preview-insv /path/to/original.insv \
  /path/to/DepthAnythingV2SmallF16.mlpackage /tmp/a1-stereo.png 10 0.02
```

The last two arguments are seconds into the recording and maximum disparity as a fraction of one eye's image width. The default disparity is 0.02 and the range is 0 through 0.04. At 0, both eyes use the same view for comparison. The model accepts a calibrated 80° horizontal perspective crop rendered directly to a BGRA IOSurface. Core ML predicts relative inverse depth asynchronously for the decoded pair. Metal estimates a robust disparity scale, feathers displacement near depth edges and the viewport boundary, and samples the original fisheyes for both eyes. A stale timestamp or a flat depth estimate produces mono. The app shares input and output images through Core Video and reads pixels back only for PNG export.

On Apple M5, three stereo stills across two original A1 clips took 26.59–29.80 ms per 518 × 392 Core ML prediction and 1.27–1.56 ms to render both 1024 × 775 eyes in Metal. These are desktop still-frame timings and exclude model compilation, model load, file decoding and PNG export. At zero disparity the two output images matched pixel for pixel. A synthetic Metal test also covers eye order and mono fallback for a flat or stale depth map. The prototype uses relative depth and viewport-space disparity with a shared 80° projection. Temporal depth consistency, true disocclusion handling, independent headset projection, and head translation remain future work.

## Offline spherical depth prototype

Generate a sidecar from an original A1 recording and the same Depth Anything V2 Small Core ML model used by the desktop stereo preview. This command runs without a headset.

```sh
swift run -c release swiftxr-shell --generate-spherical-depth-insv \
  /path/to/original.insv /path/to/DepthAnythingV2SmallF16.mlpackage /path/to/a1.insvdepth 10 12 1
```

The optional arguments are start time in seconds, number of frames (or `all` to continue to end of file), and source-frame stride. Defaults are zero, one frame, and stride one. The parent directory must already exist. The destination directory is published only after processing the selected range up to end of file and it must be new.

Metal samples the six overlapping perspective views directly from each synchronized fisheye pair. The offline command uses the CPU and Neural Engine Core ML configuration. Adjacent views are fit jointly over their shared directions to reduce scale and offset disagreement, then blended into a 1024 × 512 equirectangular atlas. The CPU reads the six predicted maps for the alignment and atlas assembly. The recorded RGB pixels stay on the native texture path. This is a small global affine fit inspired by the overlapping perspective method in [360MonoDepth](https://openaccess.thecvf.com/content/CVPR2022/html/Rey-Area_360MonoDepth_High-Resolution_360deg_Monocular_Depth_Estimation_CVPR_2022_paper.html).

Each sidecar contains:

- `manifest.json` with the format version, original recording and model SHA-256 fingerprints, atlas projection and its camera-space quaternion, requested stride, and actual synchronized PTS for each frame.
- `depth.f16.lzfse` and `confidence.u8.lzfse` with separately compressed, row-major frame blocks. Use the manifest's byte offsets and lengths for random access. A decoded depth block is little-endian Float16 relative inverse range, and a decoded confidence block is one byte per pixel based on view support and agreement.
- `preview-depth.png` and `preview-confidence.png` with the first frame shown as grayscale. Lighter depth pixels represent nearer estimates. Confidence zero marks unusable depth.

The atlas is camera-fixed. Longitude increases to the right, the top points up and the centre is the camera's forward direction. Consumers should transform their stabilized camera ray through the inverse of `atlasToCameraQuaternionXYZW` before indexing the atlas. Relative depth is normalized per frame. The current sidecar cannot guarantee temporally stable stereo or metric depth. Broad sky and water regions can retain visible face transitions. Confidence is a blending heuristic. The opt-in path below consumes this sidecar.

On the M5 release build, 12 consecutive A1 frames took 2.00 s of offline processing after model load and the initial seek. Each atlas had full coverage. The mean overlap error dropped from about 0.192 to 0.112 in the fit's relative units. The compressed depth and confidence blocks occupied 5.03 MiB in total, about 0.42 MiB per frame on this clip. A stride-two run on a second clip produced and decoded three frames through end of file. The cache test also decoded every block in reverse order and checked dimensions, finite values and coverage.

## Shared Metal reprojection preview and playback

Threshold Home can opt into the local `DepthReprojectionCore` package on macOS 15 or later. The comparison command decodes a matching timestamp from the original recording and a version-1 compressed sidecar. It verifies the recording fingerprint. The top row of the PNG shows direct calibrated rotation-only video and the bottom row shows left and right depth reprojection. Uncovered pixels retain the direct video in each eye.

```sh
THRESHOLD_DEPTH_CORE_PATH=/path/to/threshold-depth-project \
  swift run -c release swiftxr-shell --depth-reprojection-insv \
  /path/to/original.insv /path/to/a1.insvdepth /tmp/a1-reprojection.png \
  10.243567 INVERSE_SCALE INVERSE_OFFSET 0.064 -12
```

Set `INVERSE_SCALE` and `INVERSE_OFFSET` to map that sidecar's relative values to inverse metres. They depend on the recording and the model. The optional eye baseline is in metres and yaw is in degrees. A baseline of zero is the alignment control. The command reports GPU median and p95 over 100 submissions per mode at 1024×1024 per eye after 20 warm-up frames. It excludes decoding, PNG export and headset scheduling from those timings.

For a development playback run, launch the same local build with `THRESHOLD_INSV_DEPTH_SIDECAR`, `THRESHOLD_INSV_DEPTH_SCALE` and `THRESHOLD_INSV_DEPTH_OFFSET` in its environment, then open the matching recording in Threshold Home. The app uses the tracked eye poses and the per-eye OpenXR FOVs. The depth sidecar is read ahead off the display thread, the prepared mesh is reused until its video timestamp changes, and seeking invalidates the cached depth. The existing rotation-only video covers any frame without matched depth or valid positional tracking, and any hole in a depth view. The seam overlay uses the original calibrated renderer.

`THRESHOLD_INSV_DIAGNOSTICS=1` adds the number of depth-rendered frames, GPU p95 and skipped predicted display periods. Start with the same clip and pose range in both modes. The integration currently uses a single depth observation. Temporal keyframes, background refinement and headset validation remain open. Sidecar normalization is per frame, so this path still needs a reliable clip calibration for judging stereo stability.

## Desktop comparison from cached DA360 disparity

`ThresholdHome/Tools/DepthPreview/compare.py` produces a synchronized, three-row video with mono, raw cached-depth stereo, and stabilized cached-depth stereo, in that order. Each row has the left and right eye views side by side. It also writes a standalone stabilized side-by-side video and a metrics JSON file. This desktop tool uses Python with NumPy and OpenCV, FFmpeg on the path, and the existing `swiftxr-shell` executable. It doesn't run model inference.

```sh
python ThresholdHome/Tools/DepthPreview/compare.py a1-raw-disparity.npz /tmp/a1-depth-review \
  --recording original.insv --shell /path/to/swiftxr-shell --yaw -15 --strength 0.02
```

The input NPZ contains a `float32` `disparity` array shaped `[frame, height, width]` with positive relative inverse range in camera-fixed equirectangular coordinates, and a matching `pts_seconds` array of evenly spaced video timestamps. The tool verifies the PTS returned by the native decoder. Use a cache generated from this exact recording. For testing with already decoded RGB, supply `--rgb-directory` with camera-fixed PNG panoramas and a `frames.json` list of objects containing `name` and `pts_seconds`.

The two stereo rows share the same fixed clip disparity range, virtual baseline, edge rejection, and conservative reduction in likely sky or water. The stabilized row multiplies each map by a bounded gain estimated from textured non-blue regions with consistent forward and backward optical flow. An offline temporal filter removes rapid changes in that gain while preserving its slower trend. The metrics show both the estimated terrain scale steps and the disparity residual across all accepted image tracks. Both may include genuine scene motion. The preview reprojects the decoded panorama at a fixed perspective heading. Headset rendering from the cache and comfort testing remain separate work.

On the two public A1 excerpts, the 95th-percentile estimated terrain scale step fell from 3.72% to 0.45% over 60 coastal frames and from 4.86% to 0.42% over 44 terrace frames. The corresponding tracked disparity change fell from 2.12% to 1.54% and from 3.31% to 1.93% of the fixed clip span. These short clips measure changes around tracked image features.

## Depth-aware rendering extension

`INSVFramePair` carries the two read-only planar GPU sources and their shared presentation time. `INSVMetadata` retains the original calibration variants and raw telemetry. `INSVRenderer` accepts a ray transform, FOV and destination render encoder. The desktop and offline prototypes use this projection to render calibrated rectilinear crops into Metal textures at the model's input resolution.

Schedule Core ML inference asynchronously and bound how many video frames it retains. Associate every result with its source presentation timestamp and seek generation. Include projection, metric scale or relative-depth normalization, and a confidence texture in the result. Upload or share the resulting depth into GPU-resident textures and discard stale inference after seeks. An optional cache can key depth by recording fingerprint, PTS, projection version and model version.

For stereo and limited 6DoF, intersect each eye's rays with the matched depth surface using a configurable virtual baseline and clamped head translation around the common centre. Sample the original calibrated fisheye textures for colour. Use confidence, occlusion tests and conservative filling to fall back to the monoscopic path near disocclusions or when depth is missing. Preserve the existing independent per-eye FOV, predicted orientation and compositor submission. Temporal depth consistency is required before enabling noticeable parallax by default.

## Upstream attribution

- [GyroView at `4c940be60c5d12433d795bce1f0ba4f4e077d20c`](https://github.com/bubo-squared/GyroView/tree/4c940be60c5d12433d795bce1f0ba4f4e077d20c), copyright 2026 Bubo². The trailer and calibration layouts, lens pose equations, SPS profile recovery, and A1 gyro conventions were adapted from the MIT-licensed core, shaders and design notes. See the [retained MIT licence](third-party/GyroView-MIT.txt). The separate insta360py fixtures carry [ReignBock's MIT licence](https://github.com/bubo-squared/GyroView/blob/4c940be60c5d12433d795bce1f0ba4f4e077d20c/test/fixtures/thirdparty/insta360py/LICENSE.insta360py). Those fixtures and the browser bundle components (Three.js MIT and Mediabunny MPL-2.0 in [upstream's bundle notice](https://github.com/bubo-squared/GyroView/blob/4c940be60c5d12433d795bce1f0ba4f4e077d20c/apps/library/thirdPartyNotice.ts)) are outside the port. [Upstream licence](https://github.com/bubo-squared/GyroView/blob/4c940be60c5d12433d795bce1f0ba4f4e077d20c/LICENSE) · [Live player](https://insv-player.com/).
- [insta360-rs at `c238bd9f2d2fad8af6a8df5d5e5455bc1950f193`](https://github.com/OpenSpeleo/insta360-rs/tree/c238bd9f2d2fad8af6a8df5d5e5455bc1950f193) was consulted for ISO BMFF and INSV layout, field 80, and preservation of raw telemetry. The Rust code is [Apache-2.0](https://github.com/OpenSpeleo/insta360-rs/blob/c238bd9f2d2fad8af6a8df5d5e5455bc1950f193/LICENSE.md). [Its NOTICE](https://github.com/OpenSpeleo/insta360-rs/blob/c238bd9f2d2fad8af6a8df5d5e5455bc1950f193/NOTICE.md) declares separate vendor terms for the SDK/Studio data crates. No Rust code, data crates, SDK/Studio assets or their models are distributed with Threshold Home.
