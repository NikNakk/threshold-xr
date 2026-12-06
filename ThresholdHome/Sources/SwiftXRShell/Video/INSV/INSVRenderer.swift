// Calibrated projection equations and lens conventions adapted from GyroView (MIT).
import Metal
import simd

/// A prediction belongs to one decoded pair and its calibrated perspective view.
struct INSVStereoEye {
    let depth: any MTLTexture
    let range: any MTLBuffer
    let presentationTime: Double
    // Signed half of the maximum inter-eye disparity, in viewport-width units.
    let shift: Float
}

final class INSVRenderer {
    private struct LensUniforms {
        var rotation: SIMD4<Float>
        var intrinsics: SIMD4<Float>
        var radial: SIMD4<Float>
        var distortion: SIMD4<Float>
        var range: SIMD4<Float>
        var color: SIMD4<Float>

        init(lens: INSVLens, color: INSVColor) {
            rotation = lens.bodyToLens.vector
            intrinsics = SIMD4(lens.centre.x, lens.centre.y, lens.focal.x, lens.focal.y)
            radial = lens.radial
            distortion = lens.distortion
            range = color.range
            self.color = color.matrix
        }
    }

    private struct Uniforms {
        var viewToBody: simd_float3x3
        var fov: SIMD4<Float>
        // x = seam overlay, y = sRGB render target, z = equirectangular output.
        var options: SIMD4<UInt32>
        var front: LensUniforms
        var back: LensUniforms
    }

    private let pipeline: any MTLRenderPipelineState
    private let stereoPipeline: (any MTLRenderPipelineState)?
    private let offsetPipeline: any MTLRenderPipelineState
    private let depthRangePipeline: (any MTLComputePipelineState)?
    private let matchPipeline: any MTLComputePipelineState
    private let exposureGain: any MTLBuffer
    private var previousPairTime: Double?
    private var previousCommand: (any MTLCommandBuffer)?
    private let sampler: any MTLSamplerState
    private let srgbTarget: Bool

    init(device: any MTLDevice, pixelFormat: MTLPixelFormat, enableStereo: Bool = false) throws {
        let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "INSV direct fisheye"
        descriptor.vertexFunction = library.makeFunction(name: "insv_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "insv_fragment")
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        descriptor.label = "INSV fisheye along depth-warped rays"
        descriptor.fragmentFunction = library.makeFunction(name: "insv_offset_fragment")
        offsetPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        descriptor.fragmentFunction = library.makeFunction(name: "insv_fragment")
        if enableStereo {
            guard let fragment = library.makeFunction(name: "insv_stereo_fragment"),
                  let depthRange = library.makeFunction(name: "insv_depth_range") else {
                throw VideoRendererError.shaderFunctionMissing("INSV stereo shaders")
            }
            descriptor.label = "INSV stereo fisheye"
            descriptor.fragmentFunction = fragment
            stereoPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            depthRangePipeline = try device.makeComputePipelineState(function: depthRange)
        } else {
            stereoPipeline = nil
            depthRangePipeline = nil
        }
        guard let matcher = library.makeFunction(name: "insv_match_exposure"),
              let gain = device.makeBuffer(length: MemoryLayout<Float>.stride, options: .storageModePrivate) else {
            throw VideoRendererError.shaderFunctionMissing("insv_match_exposure")
        }
        matchPipeline = try device.makeComputePipelineState(function: matcher)
        exposureGain = gain
        srgbTarget = pixelFormat == .bgra8Unorm_srgb || pixelFormat == .rgba8Unorm_srgb
        let sampling = MTLSamplerDescriptor()
        sampling.minFilter = .linear
        sampling.magFilter = .linear
        guard let sampler = device.makeSamplerState(descriptor: sampling) else {
            throw VideoRendererError.samplerCreationFailed
        }
        self.sampler = sampler
    }

    /// Estimate a restrained luminance correction once per decoded pair. Encoders
    /// that share this renderer submit on the same Metal command queue.
    func prepare(_ pair: INSVFramePair, calibration: INSVCalibration,
                 commandBuffer: any MTLCommandBuffer) throws {
        let previousSubmitted = previousCommand.map { $0.status.rawValue >= MTLCommandBufferStatus.committed.rawValue
            && $0.status != .error } ?? false
        guard !previousSubmitted || pair.time != previousPairTime else { return }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw VideoRendererError.renderEncoderCreationFailed
        }
        var front = LensUniforms(lens: calibration.lenses[0], color: pair.front.color)
        var back = LensUniforms(lens: calibration.lenses[1], color: pair.back.color)
        var continuation: UInt32 = previousSubmitted
            && previousPairTime.map { pair.time > $0 && pair.time - $0 < 0.25 } == true ? 1 : 0
        encoder.label = "INSV exposure match"
        encoder.setComputePipelineState(matchPipeline)
        encoder.setBytes(&front, length: MemoryLayout<LensUniforms>.stride, index: 0)
        encoder.setBytes(&back, length: MemoryLayout<LensUniforms>.stride, index: 1)
        encoder.setBytes(&continuation, length: MemoryLayout<UInt32>.stride, index: 2)
        encoder.setBuffer(exposureGain, offset: 0, index: 3)
        encoder.setTexture(pair.front.y, index: 0)
        encoder.setTexture(pair.front.uv, index: 1)
        encoder.setTexture(pair.back.y, index: 2)
        encoder.setTexture(pair.back.uv, index: 3)
        encoder.setSamplerState(sampler, index: 0)
        encoder.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        encoder.endEncoding()
        previousPairTime = pair.time
        previousCommand = commandBuffer
    }

    func prepareStereoDepth(_ depth: any MTLTexture, commandBuffer: any MTLCommandBuffer) throws -> any MTLBuffer {
        guard let depthRangePipeline,
              let range = commandBuffer.device.makeBuffer(length: MemoryLayout<SIMD2<Float>>.stride, options: .storageModePrivate),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw INSVError.invalid("Could not prepare the stereo depth range")
        }
        encoder.label = "INSV relative depth range"
        encoder.setComputePipelineState(depthRangePipeline)
        encoder.setTexture(depth, index: 0)
        encoder.setBuffer(range, offset: 0, index: 0)
        encoder.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        encoder.endEncoding()
        return range
    }

    /// Shared by OpenXR, preview and future GPU inference passes. Coordinates in the
    /// incoming projection are right, up, backward, as in OpenXR. There is no eye position.
    func encode(_ pair: INSVFramePair, calibration: INSVCalibration, viewToBody: simd_float3x3,
                fov: SIMD4<Float>, showSeams: Bool = false, panorama: Bool = false,
                stereo: INSVStereoEye? = nil, previewLens: UInt32 = 0,
                rayOffsets: (texture: any MTLTexture, atlasToBody: simd_float3x3)? = nil,
                encoder: any MTLRenderCommandEncoder) {
        var uniforms = Uniforms(viewToBody: viewToBody, fov: fov,
            options: SIMD4(showSeams ? 1 : 0, srgbTarget ? 1 : 0, panorama ? 1 : 0, previewLens),
            front: LensUniforms(lens: calibration.lenses[0], color: pair.front.color),
            back: LensUniforms(lens: calibration.lenses[1], color: pair.back.color))
        if !panorama, let rayOffsets {
            // Depth reprojection: each pixel samples the lenses along the ray the depth warp found
            // for it (DepthReprojectionCore's source-ray offsets), at the lenses' full resolution.
            encoder.setRenderPipelineState(offsetPipeline)
            var atlasToBody = rayOffsets.atlasToBody
            encoder.setFragmentBytes(&atlasToBody, length: MemoryLayout<simd_float3x3>.stride, index: 2)
            encoder.setFragmentTexture(rayOffsets.texture, index: 4)
        } else if !panorama, let stereo, let stereoPipeline, stereo.presentationTime == pair.time, stereo.shift != 0 {
            encoder.setRenderPipelineState(stereoPipeline)
            var shift = stereo.shift
            encoder.setFragmentBytes(&shift, length: MemoryLayout<Float>.stride, index: 2)
            encoder.setFragmentBuffer(stereo.range, offset: 0, index: 3)
            encoder.setFragmentTexture(stereo.depth, index: 4)
        } else {
            encoder.setRenderPipelineState(pipeline)
        }
        encoder.setCullMode(.none)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBuffer(exposureGain, offset: 0, index: 1)
        encoder.setFragmentTexture(pair.front.y, index: 0)
        encoder.setFragmentTexture(pair.front.uv, index: 1)
        encoder.setFragmentTexture(pair.back.y, index: 2)
        encoder.setFragmentTexture(pair.back.uv, index: 3)
        encoder.setFragmentSamplerState(sampler, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Vertex { float4 position [[position]]; float2 unit; };
    struct Lens {
        float4 rotation, intrinsics, radial, distortion, range, color;
    };
    struct Uniforms {
        float3x3 viewToBody;
        float4 fov;
        uint4 options;
        Lens front, back;
    };
    struct Projection { float2 uv; float weight; };

    vertex Vertex insv_vertex(uint id [[vertex_id]]) {
        const float2 points[] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
        const float2 p = points[id];
        return { float4(p, 0, 1), (p + 1) * 0.5 };
    }

    float3 rotate_ray(float4 q, float3 ray) {
        const float3 t = 2 * cross(q.xyz, ray);
        return ray + q.w * t + cross(q.xyz, t);
    }

    Projection project(float3 ray, constant Lens &lens) {
        const float3 d = rotate_ray(lens.rotation, ray);
        // 95° to 85° feather. Limit projection to the overlap with the other lens.
        const float axisWeight = smoothstep(-0.0871557, 0.0871557, d.z);
        if (axisWeight <= 0) return { float2(0), 0 };
        float2 plane;
        if (lens.distortion.w < 0) {
            const float lateral = length(d.xy);
            const float angle = atan2(lateral, d.z);
            const float4 c = lens.radial;
            const float radius = angle * (c.x + angle * (c.y + angle * (c.z + angle * c.w)));
            plane = radius * d.xy / max(lateral, 1e-7);
        } else {
            const float depth = d.z + lens.distortion.w;
            if (depth <= 1e-4) return { float2(0), 0 };
            const float2 m = d.xy / depth;
            const float r2 = dot(m, m);
            const float4 k = lens.radial;
            const float radial = 1 + r2 * (k.x + r2 * (k.y + r2 * (k.z + r2 * (k.w + r2 * lens.distortion.x))));
            const float p1 = lens.distortion.y, p2 = lens.distortion.z;
            plane = (radial * m + float2(2 * p1 * m.x * m.y + p2 * (r2 + 2 * m.x * m.x),
                                        p1 * (r2 + 2 * m.y * m.y) + 2 * p2 * m.x * m.y))
                    * lens.intrinsics.zw;
        }
        const float2 uv = lens.intrinsics.xy + plane;
        const float2 border = min(uv, 1 - uv);
        const float weight = axisWeight * smoothstep(0.0, 0.008, min(border.x, border.y));
        return { uv, weight };
    }

    float3 srgb_encode(float3 value) {
        const float3 linear = max(value, 0.0);
        return select(1.055 * pow(linear, float3(1.0 / 2.4)) - 0.055,
                      12.92 * linear, linear <= 0.0031308);
    }

    float3 sample_linear(texture2d<float> y, texture2d<float> uv, sampler sampling,
                         float2 position, constant Lens &lens) {
        const float luma = (y.sample(sampling, position).r - lens.range.x) * lens.range.y;
        const float2 chroma = (uv.sample(sampling, position).rg - lens.range.z) * lens.range.w;
        const float kr = lens.color.x, kb = lens.color.y;
        const float r = luma + (2 - 2 * kr) * chroma.y;
        const float b = luma + (2 - 2 * kb) * chroma.x;
        const float g = (luma - kr * r - kb * b) / (1 - kr - kb);
        const float3 rgb = clamp(float3(r, g, b), 0.0, 1.0);
        float3 linear = rgb;
        const int transfer = int(lens.color.z);
        if (transfer == 0) {
            linear = select(pow((rgb + 0.099) / 1.099, float3(1.0 / 0.45)), rgb / 4.5, rgb < 0.081);
        } else if (transfer == 1) {
            linear = select(pow((rgb + 0.055) / 1.055, float3(2.4)), rgb / 12.92, rgb <= 0.04045);
        } else if (transfer == 2) {
            linear = select((exp((rgb - 0.55991073) / 0.17883277) + 0.28466892) / 12,
                            rgb * rgb / 3, rgb <= 0.5);
            linear *= pow(max(dot(linear, float3(0.2627, 0.6780, 0.0593)), 1e-5), 0.2) * 5;
        } else if (transfer == 3) {
            const float3 p = pow(rgb, float3(1.0 / 78.84375));
            linear = pow(max(p - 0.8359375, 0.0) / (18.8515625 - 18.6875 * p),
                         float3(1.0 / 0.1593017578)) * 100;
        }
        if (lens.color.w > 0) {
            const float3x3 to709 = float3x3(float3(1.6605, -0.1246, -0.0182),
                                           float3(-0.5876, 1.1329, -0.1006),
                                           float3(-0.0728, -0.0083, 1.1187));
            linear = max(to709 * linear, 0.0);
        }
        if (transfer == 2 || transfer == 3) {
            // Highlight rolloff for the existing SDR OpenXR swapchain.
            const float peak = max(linear.r, max(linear.g, linear.b));
            linear *= (1 + peak / 16) / (1 + peak);
        }
        return linear;
    }

    kernel void insv_match_exposure(constant Lens &front [[buffer(0)]], constant Lens &back [[buffer(1)]],
                                    constant uint &continued [[buffer(2)]], device float &gain [[buffer(3)]],
                                    texture2d<float> y0 [[texture(0)]], texture2d<float> uv0 [[texture(1)]],
                                    texture2d<float> y1 [[texture(2)]], texture2d<float> uv1 [[texture(3)]],
                                    sampler sampling [[sampler(0)]]) {
        constexpr float3 luma = float3(0.2126, 0.7152, 0.0722);
        uint histogram[17] = {};
        uint count = 0;
        for (uint index = 0; index < 64; ++index) {
            const float angle = (float(index) + 0.5) * (6.2831853 / 64);
            const float3 ray = float3(cos(angle), sin(angle), 0);
            const Projection a = project(ray, front), b = project(ray, back);
            if (a.weight < 0.12 || b.weight < 0.12) continue;
            const float3 rgb0 = sample_linear(y0, uv0, sampling, a.uv, front);
            const float3 rgb1 = sample_linear(y1, uv1, sampling, b.uv, back);
            const float aY = dot(rgb0, luma), bY = dot(rgb1, luma);
            if (min(aY, bY) < 0.04 || max(aY, bY) > 0.9) continue;
            // Reject pairs with very different chromaticity, e.g. occlusion.
            if (distance(rgb0 / aY, rgb1 / bY) > 0.5) continue;
            const float difference = log2(aY / bY);
            if (abs(difference) > 1.0) continue;
            histogram[uint(round(clamp(difference, -0.5, 0.5) * 16 + 8))]++;
            count++;
        }
        float target = 0;
        if (count >= 16) {
            uint accumulated = 0;
            for (uint i = 0; i < 17; ++i) {
                accumulated += histogram[i];
                if (accumulated * 2 >= count) {
                    target = (float(i) - 8) * (0.5 / 16);
                    break;
                }
            }
        }
        gain = continued != 0 ? mix(gain, target, 0.15) : target;
    }

    float3 view_ray(float2 unit, constant Uniforms &u) {
        return float3(mix(u.fov.x, u.fov.y, unit.x), mix(u.fov.z, u.fov.w, unit.y), -1);
    }

    float4 insv_colour_body(float3 ray, constant Uniforms &u, float gain,
                            texture2d<float> y0, texture2d<float> uv0,
                            texture2d<float> y1, texture2d<float> uv1, sampler sampling) {
        const Projection a = project(ray, u.front), b = project(ray, u.back);
        if (u.options.w == 1) {
            const float3 rgb = a.weight > 0 ? exp2(-gain) * sample_linear(y0, uv0, sampling, a.uv, u.front) : float3(0);
            return float4(clamp(rgb, 0.0, 1.0), a.weight);
        }
        if (u.options.w == 2) {
            const float3 rgb = b.weight > 0 ? exp2(gain) * sample_linear(y1, uv1, sampling, b.uv, u.back) : float3(0);
            return float4(clamp(rgb, 0.0, 1.0), b.weight);
        }
        const float weight = a.weight + b.weight;
        if (weight <= 1e-6) return float4(0, 0, 0, 1);
        float3 rgb = float3(0);
        const float match = exp2(gain);
        if (a.weight > 0) rgb += (a.weight / match) * sample_linear(y0, uv0, sampling, a.uv, u.front);
        if (b.weight > 0) rgb += (b.weight * match) * sample_linear(y1, uv1, sampling, b.uv, u.back);
        rgb /= weight;
        if (u.options.x != 0 && a.weight > 0 && b.weight > 0) rgb = mix(rgb, float3(1, 0.15, 0), 0.5);
        return float4(clamp(u.options.y != 0 ? rgb : srgb_encode(rgb), 0.0, 1.0), 1);
    }

    float4 insv_colour(float3 view, constant Uniforms &u, float gain,
                       texture2d<float> y0, texture2d<float> uv0,
                       texture2d<float> y1, texture2d<float> uv1, sampler sampling) {
        return insv_colour_body(normalize(u.viewToBody * view), u, gain, y0, uv0, y1, uv1, sampling);
    }

    // `offsets` is DepthReprojectionCore's source-ray output for this eye at the same size: rgb is the
    // depth-warped source ray minus the rotation-only one (atlas axes), alpha marks pixels the warp covered.
    // The rotation-only ray of the atlas is this view's ray in body axes, so the warped ray is that plus
    // the offset turned into body axes. Uncovered pixels keep the direct, rotation-only ray.
    fragment float4 insv_offset_fragment(Vertex in [[stage_in]], constant Uniforms &u [[buffer(0)]],
                                         const device float &gain [[buffer(1)]],
                                         constant float3x3 &atlasToBody [[buffer(2)]],
                                         texture2d<float> y0 [[texture(0)]], texture2d<float> uv0 [[texture(1)]],
                                         texture2d<float> y1 [[texture(2)]], texture2d<float> uv1 [[texture(3)]],
                                         texture2d<float, access::read> offsets [[texture(4)]],
                                         sampler sampling [[sampler(0)]]) {
        float3 ray = normalize(u.viewToBody * view_ray(in.unit, u));
        const uint2 size(offsets.get_width(), offsets.get_height());
        // From the view coordinate rather than the fragment position, so the pass may use a viewport
        // anywhere in its target as long as it is the offsets' size.
        const float4 offset = offsets.read(min(uint2(float2(in.unit.x, 1 - in.unit.y) * float2(size)), size - 1));
        if (offset.a > 0.5) ray = normalize(ray + atlasToBody * offset.xyz);
        return insv_colour_body(ray, u, gain, y0, uv0, y1, uv1, sampling);
    }
    fragment float4 insv_fragment(Vertex in [[stage_in]], constant Uniforms &u [[buffer(0)]],
                                  const device float &gain [[buffer(1)]],
                                  texture2d<float> y0 [[texture(0)]], texture2d<float> uv0 [[texture(1)]],
                                  texture2d<float> y1 [[texture(2)]], texture2d<float> uv1 [[texture(3)]],
                                  sampler sampling [[sampler(0)]]) {
        float3 view = float3(mix(u.fov.x, u.fov.y, in.unit.x), mix(u.fov.z, u.fov.w, in.unit.y), -1);
        if (u.options.z != 0) {
            const float longitude = (in.unit.x - 0.5) * 6.2831853;
            const float latitude = (in.unit.y - 0.5) * 3.14159265;
            view = float3(sin(longitude) * cos(latitude), sin(latitude), -cos(longitude) * cos(latitude));
        }
        return insv_colour(view, u, gain, y0, uv0, y1, uv1, sampling);
    }

    kernel void insv_depth_range(texture2d<float, access::read> depth [[texture(0)]],
                                 device float2 &range [[buffer(0)]]) {
        // Use the same rectilinear crop as the colour view. Estimate a robust scale
        // over a sparse grid so a single bad pixel cannot swing the stereo strength.
        constexpr uint grid = 16;
        uint buckets[32] = {};
        float values[grid * grid];
        uint count = 0;
        float low = INFINITY, high = -INFINITY;
        const uint2 size = uint2(depth.get_width(), depth.get_height());
        for (uint y = 0; y < grid; ++y) {
            for (uint x = 0; x < grid; ++x) {
                const uint2 px = ((uint2(x, y) * 2 + 1) * size) / (grid * 2);
                const float value = depth.read(px).r;
                if (!isfinite(value)) continue;
                low = min(low, value);
                high = max(high, value);
                values[count++] = value;
            }
        }
        range = float2(0);
        if (count < grid * grid / 2 || high - low <= 1e-5) return;
        for (uint i = 0; i < count; ++i) {
            buckets[uint(clamp((values[i] - low) / (high - low), 0.0, 1.0) * 31)]++;
        }
        uint seen = 0;
        uint lower = 0, upper = 31;
        bool foundLower = false;
        for (uint i = 0; i < 32; ++i) {
            seen += buckets[i];
            if (seen >= count * 0.05 && !foundLower) { lower = i; foundLower = true; }
            if (seen >= count * 0.95) { upper = min(31u, i + 1); break; }
        }
        const float nearValue = mix(low, high, float(upper) / 31);
        const float farValue = mix(low, high, float(lower) / 31);
        if (nearValue - farValue > 1e-5) range = float2(farValue, 1 / (nearValue - farValue));
    }

    float relative_disparity(texture2d<float> depth, sampler sampling, float2 uv, float2 range) {
        const float value = depth.sample(sampling, uv).r;
        return isfinite(value) ? saturate((value - range.x) * range.y) : 0;
    }

    fragment float4 insv_stereo_fragment(Vertex in [[stage_in]], constant Uniforms &u [[buffer(0)]],
                                         const device float &gain [[buffer(1)]],
                                         constant float &shift [[buffer(2)]],
                                         const device float2 &range [[buffer(3)]],
                                         texture2d<float> y0 [[texture(0)]], texture2d<float> uv0 [[texture(1)]],
                                         texture2d<float> y1 [[texture(2)]], texture2d<float> uv1 [[texture(3)]],
                                         texture2d<float> depth [[texture(4)]],
                                         sampler sampling [[sampler(0)]]) {
        const float2 uv = float2(in.unit.x, 1 - in.unit.y);
        const float disparity = relative_disparity(depth, sampling, uv, range);
        const float dx = 1.5 / float(depth.get_width());
        // First inverse-warp estimate and one correction. Reduce the shift in
        // discontinuities where a single depth image cannot recover a hidden surface.
        const float initial = uv.x + shift * disparity;
        const float displaced = relative_disparity(depth, sampling, float2(initial, uv.y), range);
        const float left = relative_disparity(depth, sampling, uv - float2(dx, 0), range);
        const float right = relative_disparity(depth, sampling, uv + float2(dx, 0), range);
        const float edge = max(abs(right - left), abs(disparity - displaced));
        const float border = min(uv.x, 1 - uv.x);
        const float trust = (1 - smoothstep(0.09, 0.24, edge)) * smoothstep(abs(shift), abs(shift) + 0.025, border);
        const float2 unit = in.unit + float2(shift * displaced * trust, 0);
        return insv_colour(view_ray(unit, u), u, gain, y0, uv0, y1, uv1, sampling);
    }
    """
}
