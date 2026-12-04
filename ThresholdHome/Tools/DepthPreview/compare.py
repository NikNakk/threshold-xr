#!/usr/bin/env python3
"""Render a desktop A/B from DA360 float32 disparity and timestamped A1 panoramas."""
import argparse
import json
import math
import re
import subprocess
import tempfile
from pathlib import Path

import cv2
import numpy as np


EYE_WIDTH = 768
EYE_HEIGHT = 432


def load_depth(cache):
    with np.load(cache, allow_pickle=False) as archive:
        depth = archive["disparity"]
        pts = archive["pts_seconds"]
    if (depth.dtype != np.float32 or depth.ndim != 3 or depth.shape[1] < 32
            or depth.shape[2] != 2 * depth.shape[1] or pts.shape != (len(depth),)
            or len(pts) < 2 or not np.isfinite(pts).all() or not (np.diff(pts) > 0).all()
            or not (np.isfinite(depth) & (depth > 0)).all()):
        raise ValueError("Expected positive float32 2:1 disparity and increasing PTS in seconds")
    interval = float(np.median(np.diff(pts)))
    if not np.allclose(np.diff(pts), interval, rtol=0.01):
        raise ValueError("Desktop comparison requires evenly spaced cached frames")
    return depth, pts, interval


def read_rgb(args, pts, interval, width, height):
    if args.rgb_directory:
        directory = args.rgb_directory
        entries = json.loads((directory / "frames.json").read_text())
        actual = np.array([item["pts_seconds"] for item in entries])
        if actual.shape != pts.shape or not np.allclose(actual, pts, atol=2e-6, rtol=0):
            raise ValueError("RGB manifest PTS do not match the depth cache")
        paths = [directory / entry["name"] for entry in entries]
        frames = [cv2.imread(str(path)) for path in paths]
        if any(frame is None for frame in frames):
            raise ValueError("Could not read a frame listed in the RGB manifest")
        return [cv2.resize(frame, (width, height), interpolation=cv2.INTER_CUBIC)
                for frame in frames]

    frames = []
    with tempfile.TemporaryDirectory(prefix="threshold-depth-rgb-") as temporary:
        image = Path(temporary) / "frame.png"
        for index, timestamp in enumerate(pts):
            # Request just past the known PTS to allow for the decoder's earlier-frame seek.
            target = timestamp + min(0.004, 0.12 * interval)
            command = [str(args.shell.resolve()), "--preview-insv", str(args.recording),
                       str(image), f"{target:.8f}", "off"]
            result = subprocess.run(command, capture_output=True, text=True, timeout=40)
            if result.returncode:
                # A final PTS may already be the last legal seek time.
                command[-2] = f"{timestamp:.8f}"
                result = subprocess.run(command, capture_output=True, text=True, timeout=40)
            match = re.search(r"Rendered PTS ([-\d.]+) s", result.stdout)
            if result.returncode or not match or abs(float(match[1]) - timestamp) > 2e-6:
                raise ValueError(f"Could not decode cached PTS {timestamp:.6f} s: "
                                 f"{(result.stderr or result.stdout).strip()}")
            frame = cv2.imread(str(image))
            if frame is None:
                raise ValueError(f"Could not read the rendered frame at {timestamp:.6f} s")
            frames.append(cv2.resize(frame, (width, height), interpolation=cv2.INTER_CUBIC))
            if index == 0 or (index + 1) % 20 == 0:
                print(f"Decoded {index + 1}/{len(pts)}", flush=True)
    return frames


def colour_support(frame):
    """A conservative cue for blue water/sky, with no semantic claims."""
    hue, saturation, _ = cv2.split(cv2.cvtColor(frame, cv2.COLOR_BGR2HSV))
    cool = (hue >= 74) & (hue <= 140) & (saturation > 35)
    return 1 - 0.78 * cv2.GaussianBlur(cool.astype(np.float32), (0, 0), 3)


def correspondences(frames, depth, low, span):
    height, width = depth.shape[1:]
    wrap = min(48, width // 4)
    yy, xx = np.indices((height, width), dtype=np.float32)
    rows = (yy >= height * 0.08) & (yy < height * 0.92)

    def padded(image):
        return cv2.copyMakeBorder(image, 0, 0, wrap, wrap, cv2.BORDER_WRAP)

    gray = [cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY) for frame in frames]
    dis = cv2.DISOpticalFlow_create(cv2.DISOPTICAL_FLOW_PRESET_MEDIUM)
    pairs = []
    for index in range(len(gray) - 1):
        a, b = gray[index:index + 2]
        first, second = padded(a), padded(b)
        forward = dis.calc(first, second, None)[:, wrap:wrap + width]
        backward = dis.calc(second, first, None)
        map_x = np.mod(xx + forward[..., 0], width) + wrap
        map_y = yy + forward[..., 1]

        def at_target(image):
            return cv2.remap(image, map_x, map_y, cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE)

        previous = depth[index]
        current = at_target(padded(depth[index + 1]))
        consistent = np.sum((forward + at_target(backward)) ** 2, axis=2) <= 1.25**2
        photo_match = np.abs(at_target(second).astype(np.float32) - a) <= 18
        valid = (rows & consistent & photo_match & (map_y >= 1) & (map_y < height - 1))
        texture = cv2.GaussianBlur(np.abs(cv2.Laplacian(a, cv2.CV_32F)), (5, 5), 0)
        support = colour_support(frames[index])
        terrain = (valid & (support > 0.60) & (texture >= 3)
                   & (previous > low + 0.07 * span) & (current > low + 0.07 * span))
        sampled = np.s_[::3, ::3]
        terrain = terrain[sampled]
        pa, pb = previous[sampled], current[sampled]
        ratios = np.log(pb[terrain] / pa[terrain])
        reliable = len(ratios) >= 150
        step = float(np.median(ratios)) if reliable else 0.0
        if reliable:
            reliable = float(np.median(np.abs(ratios - step))) <= 0.05 and abs(step) <= 0.15
        available = valid[sampled]
        pairs.append((step if reliable else 0.0, reliable, len(ratios),
                      pa[available], pb[available]))
    return pairs


def smooth_scale(steps, interval):
    # Keep slow changes in apparent depth. Apply only the high frequency part
    # of an accumulated log-scale estimate, with a symmetric offline filter.
    trajectory = np.r_[0.0, np.cumsum(steps)]
    sigma = 0.18 / interval
    radius = max(1, min(len(trajectory) - 1, round(sigma * 3)))
    weights = np.exp(-0.5 * (np.arange(-radius, radius + 1) / sigma) ** 2)
    leading_trend = np.arange(len(trajectory)) * np.median(steps)
    detrended = trajectory - leading_trend
    filtered = np.convolve(np.pad(detrended, radius, mode="reflect"), weights / weights.sum(), mode="valid")
    correction = filtered - detrended
    correction -= correction.mean()
    return np.exp(np.clip(correction, -math.log(1.10), math.log(1.10)))


def viewport_maps(width, height, yaw):
    half_x = math.tan(math.radians(40))
    half_y = half_x * EYE_HEIGHT / EYE_WIDTH
    y, x = np.indices((EYE_HEIGHT, EYE_WIDTH), dtype=np.float32)
    tangent_x = (2 * (x + 0.5) / EYE_WIDTH - 1) * half_x
    tangent_y = (1 - 2 * (y + 0.5) / EYE_HEIGHT) * half_y
    yaw = math.radians(yaw)
    ray_x = tangent_x * math.cos(yaw) + math.sin(yaw)
    ray_forward = math.cos(yaw) - tangent_x * math.sin(yaw)
    longitude = np.arctan2(ray_x, ray_forward)
    latitude = np.arctan2(tangent_y, np.hypot(ray_x, ray_forward))
    map_x = np.mod((longitude / (2 * math.pi) + 0.5) * width - 0.5, width)
    map_y = np.clip((0.5 - latitude / math.pi) * height - 0.5, 0, height - 1)
    axial = np.sqrt(1 + tangent_x**2 + tangent_y**2)
    return map_x, map_y, axial, x, y


def make_eyes(color, disparity, support, pixel_shift, x, y):
    def smoothstep(low, high, value):
        t = np.clip((value - low) / (high - low), 0, 1)
        return t * t * (3 - 2 * t)

    def sample(values, position):
        return cv2.remap(values, position, y, cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE)

    if pixel_shift == 0:
        return color, color
    left = sample(disparity, x - 1.5)
    right = sample(disparity, x + 1.5)
    gradient = np.abs(right - left)
    border = smoothstep(pixel_shift, pixel_shift + 0.025 * EYE_WIDTH,
                        np.minimum(x, EYE_WIDTH - 1 - x))
    eyes = []
    for signed_shift in (-pixel_shift, pixel_shift):
        displaced = sample(disparity, x + signed_shift * disparity)
        edge = np.maximum(gradient, np.abs(displaced - disparity))
        trust = (1 - smoothstep(0.09, 0.24, edge)) * border * support
        eyes.append(sample(color, x + signed_shift * displaced * trust))
    return tuple(eyes)


def start_video(path, width, height, interval):
    return subprocess.Popen([
        "ffmpeg", "-hide_banner", "-loglevel", "error", "-n", "-f", "rawvideo",
        "-pix_fmt", "bgr24", "-s", f"{width}x{height}", "-r", f"{1 / interval:.8f}", "-i", "-",
        "-c:v", "libx264", "-preset", "fast", "-crf", "18", "-pix_fmt", "yuv420p",
        "-movflags", "+faststart", str(path)
    ], stdin=subprocess.PIPE)


def render(output, frames, depth, pts, interval, scale, low, span, strength, yaw):
    height, width = depth.shape[1:]
    map_x, map_y, axial, x, y = viewport_maps(width, height, yaw)
    shift = 0.5 * strength * EYE_WIDTH
    row_height = EYE_HEIGHT + 34
    grid = start_video(output / "stereo-comparison.mp4", 2 * EYE_WIDTH, 3 * row_height, interval)
    standalone = start_video(output / "stabilized-sbs.mp4", 2 * EYE_WIDTH, EYE_HEIGHT, interval)
    try:
        for index, frame in enumerate(frames):
            def project(values):
                return cv2.remap(values, map_x, map_y, cv2.INTER_LINEAR, borderMode=cv2.BORDER_WRAP)
            color = project(frame)
            inverse_range = project(depth[index])
            support = project(colour_support(frame))
            rows = []
            for label, gain in (("Mono", None), ("Raw DA360", 1), ("Stabilized DA360", scale[index])):
                if gain is None:
                    eyes = (color, color)
                else:
                    # DA360 predicts inverse range; convert to a screen-plane
                    # displacement along each ray with the same clip-wide scale.
                    disparity = np.clip((inverse_range * gain - low) / span * axial, 0, 1).astype(np.float32)
                    eyes = make_eyes(color, disparity, support, shift, x, y)
                pair = np.concatenate(eyes, axis=1)
                title = np.full((34, 2 * EYE_WIDTH, 3), 21, dtype=np.uint8)
                cv2.putText(title, f"{label}  |  left eye", (13, 23), cv2.FONT_HERSHEY_SIMPLEX,
                            .61, (235, 235, 235), 1, cv2.LINE_AA)
                cv2.putText(title, f"right eye  |  {pts[index]:.3f} s", (EYE_WIDTH + 13, 23),
                            cv2.FONT_HERSHEY_SIMPLEX, .61, (235, 235, 235), 1, cv2.LINE_AA)
                rows.extend((title, pair))
                if label == "Stabilized DA360":
                    standalone.stdin.write(pair.tobytes())
            grid.stdin.write(np.concatenate(rows, axis=0).tobytes())
    finally:
        for encoder in (grid, standalone):
            try:
                encoder.stdin.close()
            except BrokenPipeError:
                pass
        codes = [encoder.wait() for encoder in (grid, standalone)]
    if any(codes):
        raise ValueError("Could not encode the desktop preview videos")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cache", type=Path, help="DA360 NPZ with disparity and pts_seconds arrays")
    parser.add_argument("output", type=Path, help="new directory for the comparison")
    rgb = parser.add_mutually_exclusive_group(required=True)
    rgb.add_argument("--recording", type=Path, help="camera-original A1 INSV")
    rgb.add_argument("--rgb-directory", type=Path, help="camera-fixed panoramas with a matching frames.json")
    parser.add_argument("--shell", type=Path, default=".build/out/Products/Release/swiftxr-shell",
                        help="path to the native swiftxr-shell executable")
    parser.add_argument("--strength", type=float, default=0.02,
                        help="maximum inter-eye disparity as a fraction of image width")
    parser.add_argument("--yaw", type=float, default=0, help="horizontal viewing direction in degrees")
    args = parser.parse_args()
    if not 0 <= args.strength <= 0.04 or not math.isfinite(args.yaw):
        parser.error("Strength must be within 0…0.04 and yaw must be finite")

    cv2.setNumThreads(4)
    depth, pts, interval = load_depth(args.cache)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    if args.output.exists():
        parser.error("Choose a new comparison directory")
    frames = read_rgb(args, pts, interval, depth.shape[2], depth.shape[1])
    low, high = (float(x) for x in np.quantile(depth[:, ::4, ::4], (0.01, 0.99)))
    span = high - low
    if span <= 1e-6:
        raise ValueError("This cache has no usable disparity range")
    pairs = correspondences(frames, depth, low, span)
    steps = np.array([item[0] for item in pairs])
    scale = smooth_scale(steps, interval)
    corrected_steps = steps + np.diff(np.log(scale))
    reliable = np.array([item[1] for item in pairs])
    if reliable.any():
        scale_before = float(100 * np.expm1(np.quantile(np.abs(steps[reliable]), .95)))
        scale_after = float(100 * np.expm1(np.quantile(np.abs(corrected_steps[reliable]), .95)))
    else:
        scale_before = scale_after = None
    before = np.concatenate([np.abs(item[4] - item[3]) for item in pairs])
    after = np.concatenate([np.abs(item[4] * scale[index + 1] - item[3] * scale[index])
                            for index, item in enumerate(pairs)])
    report = {
        "frames": len(pts), "fps": 1 / interval, "pts_seconds": pts.tolist(),
        "stabilization_gain": scale.tolist(), "reliable_transitions": int(reliable.sum()),
        "fit_samples_per_transition": [item[2] for item in pairs],
        "estimated_terrain_scale_step_p95_pct": [scale_before, scale_after],
        "tracked_disparity_change_p95_pct_of_clip_span": [
            float(100 * np.quantile(values, .95) / span) if len(values) else None
            for values in (before, after)
        ],
        "fixed_display_range": [low, high],
        "strength": args.strength, "yaw_degrees": args.yaw,
    }
    with tempfile.TemporaryDirectory(prefix=".depth-preview-", dir=args.output.parent) as staging:
        directory = Path(staging)
        render(directory, frames, depth, pts, interval, scale, low, span, args.strength, args.yaw)
        (directory / "comparison-metrics.json").write_text(json.dumps(report, indent=2) + "\n")
        if args.output.exists():
            raise FileExistsError(args.output)
        directory.rename(args.output)
    print(f"Wrote {len(pts)} comparison frames. Terrain scale step p95: {scale_before} → {scale_after}%",
          flush=True)


if __name__ == "__main__":
    main()
