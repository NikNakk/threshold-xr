# Native OpenXR smoke test

Use the offscreen Monado simulator to check a native OpenXR client on Apple Silicon. The test creates a Metal session, clears both eyes to distinct colors, submits 120 stereo projection frames, and closes the session. It measures CPU wall time from the return of `xrWaitFrame` through `xrEndFrame`, including the probe's Metal work. Frame delivery, display latency, and headset tracking require separate hardware checks.

## Run a baseline and candidate

Install and load a Threshold-compatible Monado build with the simulator and debug-image compositor target. Let the service idle before each run. Xcode or its command-line tools and a Khronos OpenXR SDK with Metal headers and the arm64 loader must be installed. The SDK prefix defaults to `/usr/local`.

From a source checkout, build the CLI and use a new output directory for each run.

```sh
THRESHOLD_DESKTOP_ONLY=1 swift build --product threshold-xr-service
.build/debug/threshold-xr-service dev smoke --output ./baseline
# Activate the candidate stack in Threshold XR before the second run.
.build/debug/threshold-xr-service dev smoke --output ./candidate
.build/debug/threshold-xr-service dev compare ./baseline ./candidate
```

The packaged CLI is at `Threshold XR.app/Contents/Helpers/threshold-xr-service`. Use `--sdk-prefix PATH` for a different SDK installation. Use `--runtime MANIFEST` to override runtime selection for the probe process. The smoke test still configures the installed Monado LaunchAgent. An override must target that service for a valid Monado baseline.

The CLI temporarily selects the offscreen simulator and restores the previous preset at the end, including after Ctrl-C or a probe timeout. Let any active XR session finish and avoid changing presets or launching other apps during the run. If the process is forcibly killed and the simulator remains active, use `threshold-xr-service restore-headset` to restore the previous preset.

## Read the result

- `summary.txt` gives the outcome and the stage at which a run stopped.
- `report.json` records machine and OS metadata, the selected manifest, component and probe hashes, completed frames, and median and p95 submission times.
- `build.log` and `probe.log` show compiler output, native OpenXR checkpoints, and per-frame timings. Available `monado-*.log` excerpts cover the smoke session. Review paths and logs before sharing a report.

A smoke failure returns exit code 1 and still writes the report once the new output directory has been created. To exercise a loader failure, pass an absolute path to a nonexistent manifest and check for failure at the runtime stage. Compare accepts either output directories or the JSON files themselves. It exits successfully when both runs passed and prints timing deltas when the reports use the same probe, macOS version, and hardware model. For performance comparisons, repeat on the same Mac under similar load.
