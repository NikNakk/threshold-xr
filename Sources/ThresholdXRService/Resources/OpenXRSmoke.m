// A bounded native OpenXR client for Threshold's simulator smoke test.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#define XR_USE_GRAPHICS_API_METAL
#include <openxr/openxr.h>
#include <openxr/openxr_platform.h>
#include <time.h>

enum { eyeCount = 2, framesToSubmit = 120 };

static void stage(const char *name)
{
    printf("stage=%s\n", name);
}

static void fail(const char *message)
{
    fprintf(stderr, "error=%s\n", message);
    exit(1);
}

static void check(XrResult result, const char *operation)
{
    if (result != XR_SUCCESS) {
        fprintf(stderr, "error=%s returned XrResult %d\n", operation, result);
        exit(1);
    }
}

#define CHECK(call) check((call), #call)

typedef struct {
    XrSwapchain handle;
    XrSwapchainImageMetalKHR *images;
    XrExtent2Di extent;
} Eye;

static int64_t colorFormat(XrSession session)
{
    uint32_t count = 0;
    CHECK(xrEnumerateSwapchainFormats(session, 0, &count, NULL));
    if (!count) fail("The runtime advertised no swapchain formats.");
    int64_t formats[count];
    CHECK(xrEnumerateSwapchainFormats(session, count, &count, formats));
    for (uint32_t i = 0; i < count; i++) {
        switch (formats[i]) {
        case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatRGBA8Unorm_sRGB:
            return formats[i];
        }
    }
    fail("The runtime advertised no supported 8-bit RGBA or BGRA Metal format.");
    return 0;
}

static Eye createEye(XrSession session, XrViewConfigurationView view, int64_t format)
{
    XrSwapchainCreateInfo info = {
        .type = XR_TYPE_SWAPCHAIN_CREATE_INFO,
        .usageFlags = XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT,
        .format = format,
        .sampleCount = 1,
        .width = view.recommendedImageRectWidth,
        .height = view.recommendedImageRectHeight,
        .faceCount = 1,
        .arraySize = 1,
        .mipCount = 1,
    };
    Eye eye = {.extent = {(int32_t)info.width, (int32_t)info.height}};
    CHECK(xrCreateSwapchain(session, &info, &eye.handle));
    uint32_t count = 0;
    CHECK(xrEnumerateSwapchainImages(eye.handle, 0, &count, NULL));
    if (!count) fail("The swapchain has no images.");
    eye.images = calloc(count, sizeof(*eye.images));
    if (!eye.images) fail("Could not allocate swapchain image descriptors.");
    for (uint32_t i = 0; i < count; i++) eye.images[i].type = XR_TYPE_SWAPCHAIN_IMAGE_METAL_KHR;
    CHECK(xrEnumerateSwapchainImages(eye.handle, count, &count, (XrSwapchainImageBaseHeader *)eye.images));
    return eye;
}

static void renderEye(Eye eye, id<MTLCommandQueue> queue, uint32_t index)
{
    uint32_t imageIndex = 0;
    CHECK(xrAcquireSwapchainImage(eye.handle, &(XrSwapchainImageAcquireInfo){
        .type = XR_TYPE_SWAPCHAIN_IMAGE_ACQUIRE_INFO
    }, &imageIndex));
    CHECK(xrWaitSwapchainImage(eye.handle, &(XrSwapchainImageWaitInfo){
        .type = XR_TYPE_SWAPCHAIN_IMAGE_WAIT_INFO, .timeout = 1000000000
    }));
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = (__bridge id<MTLTexture>)eye.images[imageIndex].texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(index ? 0.1 : 0.6, 0.2, index ? 0.6 : 0.1, 1);
    id<MTLCommandBuffer> buffer = [queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:pass];
    if (!encoder) fail("Could not create a Metal render encoder.");
    [encoder endEncoding];
    [buffer commit];
    [buffer waitUntilCompleted];
    if (buffer.status != MTLCommandBufferStatusCompleted) {
        fail(buffer.error.localizedDescription.UTF8String ?: "The Metal command buffer did not complete.");
    }
    CHECK(xrReleaseSwapchainImage(eye.handle, &(XrSwapchainImageReleaseInfo){
        .type = XR_TYPE_SWAPCHAIN_IMAGE_RELEASE_INFO
    }));
}

static XrSessionState pollState(XrInstance instance, XrSessionState state)
{
    for (;;) {
        XrEventDataBuffer event = {.type = XR_TYPE_EVENT_DATA_BUFFER};
        XrResult result = xrPollEvent(instance, &event);
        if (result == XR_EVENT_UNAVAILABLE) return state;
        CHECK(result);
        if (event.type == XR_TYPE_EVENT_DATA_INSTANCE_LOSS_PENDING) fail("OpenXR instance loss pending.");
        if (event.type == XR_TYPE_EVENT_DATA_SESSION_STATE_CHANGED) {
            state = ((const XrEventDataSessionStateChanged *)&event)->state;
            if (state == XR_SESSION_STATE_LOSS_PENDING || state == XR_SESSION_STATE_EXITING) {
                fail("The OpenXR session ended before the probe finished.");
            }
        }
    }
}

static void submitFrames(XrInstance instance, XrSession session, XrSpace space, Eye *eyes, id<MTLCommandQueue> queue)
{
    XrSessionState state = XR_SESSION_STATE_READY;
    unsigned submitted = 0;
    while (submitted < framesToSubmit) {
        @autoreleasepool {
            state = pollState(instance, state);
            if (state == XR_SESSION_STATE_STOPPING) fail("The session stopped before all stereo frames were submitted.");
            XrFrameState frame = {.type = XR_TYPE_FRAME_STATE};
            CHECK(xrWaitFrame(session, &(XrFrameWaitInfo){.type = XR_TYPE_FRAME_WAIT_INFO}, &frame));
            uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            CHECK(xrBeginFrame(session, &(XrFrameBeginInfo){.type = XR_TYPE_FRAME_BEGIN_INFO}));
            XrFrameEndInfo end = {
                .type = XR_TYPE_FRAME_END_INFO,
                .displayTime = frame.predictedDisplayTime,
                .environmentBlendMode = XR_ENVIRONMENT_BLEND_MODE_OPAQUE,
            };
            XrCompositionLayerProjectionView projections[eyeCount];
            XrCompositionLayerProjection layer = {
                .type = XR_TYPE_COMPOSITION_LAYER_PROJECTION, .space = space,
                .viewCount = eyeCount, .views = projections,
            };
            const XrCompositionLayerBaseHeader *layers[] = {(const XrCompositionLayerBaseHeader *)&layer};
            if (frame.shouldRender) {
                XrView views[eyeCount] = {{.type = XR_TYPE_VIEW}, {.type = XR_TYPE_VIEW}};
                XrViewState viewState = {.type = XR_TYPE_VIEW_STATE};
                uint32_t count = 0;
                CHECK(xrLocateViews(session, &(XrViewLocateInfo){
                    .type = XR_TYPE_VIEW_LOCATE_INFO, .viewConfigurationType = XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
                    .displayTime = frame.predictedDisplayTime, .space = space,
                }, &viewState, eyeCount, &count, views));
                if (count != eyeCount) fail("The runtime did not locate two stereo views.");
                for (uint32_t i = 0; i < eyeCount; i++) {
                    renderEye(eyes[i], queue, i);
                    projections[i] = (XrCompositionLayerProjectionView){
                        .type = XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW,
                        .pose = views[i].pose, .fov = views[i].fov,
                        .subImage = {.swapchain = eyes[i].handle, .imageRect = {.extent = eyes[i].extent}},
                    };
                }
                end.layerCount = 1;
                end.layers = layers;
            }
            CHECK(xrEndFrame(session, &end));
            if (end.layerCount) {
                submitted++;
                printf("submit_ns=%llu\n", clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start);
            }
        }
    }
}

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    @autoreleasepool {
        stage("runtime");
        const char *extensions[] = {XR_KHR_METAL_ENABLE_EXTENSION_NAME};
        XrInstanceCreateInfo info = {
            .type = XR_TYPE_INSTANCE_CREATE_INFO,
            .applicationInfo = {.applicationName = "Threshold OpenXR Smoke", .apiVersion = XR_MAKE_VERSION(1, 0, 0)},
            .enabledExtensionCount = 1, .enabledExtensionNames = extensions,
        };
        XrInstance instance = XR_NULL_HANDLE;
        CHECK(xrCreateInstance(&info, &instance));
        XrInstanceProperties properties = {.type = XR_TYPE_INSTANCE_PROPERTIES};
        CHECK(xrGetInstanceProperties(instance, &properties));
        printf("runtime=%s\n", properties.runtimeName);

        stage("session");
        XrSystemId system;
        CHECK(xrGetSystem(instance, &(XrSystemGetInfo){
            .type = XR_TYPE_SYSTEM_GET_INFO, .formFactor = XR_FORM_FACTOR_HEAD_MOUNTED_DISPLAY,
        }, &system));
        PFN_xrVoidFunction function = NULL;
        CHECK(xrGetInstanceProcAddr(instance, "xrGetMetalGraphicsRequirementsKHR", &function));
        XrGraphicsRequirementsMetalKHR requirements = {.type = XR_TYPE_GRAPHICS_REQUIREMENTS_METAL_KHR};
        CHECK(((PFN_xrGetMetalGraphicsRequirementsKHR)function)(instance, system, &requirements));
        id<MTLDevice> device = (__bridge id<MTLDevice>)requirements.metalDevice;
        id<MTLCommandQueue> queue = [device newCommandQueue];
        if (!queue) fail("The runtime returned no usable Metal graphics device.");
        XrGraphicsBindingMetalKHR binding = {
            .type = XR_TYPE_GRAPHICS_BINDING_METAL_KHR, .commandQueue = (__bridge void *)queue,
        };
        XrSession session;
        CHECK(xrCreateSession(instance, &(XrSessionCreateInfo){
            .type = XR_TYPE_SESSION_CREATE_INFO, .next = &binding, .systemId = system,
        }, &session));
        XrViewConfigurationView views[eyeCount] = {
            {.type = XR_TYPE_VIEW_CONFIGURATION_VIEW}, {.type = XR_TYPE_VIEW_CONFIGURATION_VIEW}
        };
        uint32_t count;
        CHECK(xrEnumerateViewConfigurationViews(instance, system, XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
                                               eyeCount, &count, views));
        if (count != eyeCount) fail("The runtime did not advertise two stereo views.");
        XrSessionState state = XR_SESSION_STATE_UNKNOWN;
        while ((state = pollState(instance, state)) != XR_SESSION_STATE_READY) {
            [NSThread sleepForTimeInterval:0.01];
        }
        CHECK(xrBeginSession(session, &(XrSessionBeginInfo){
            .type = XR_TYPE_SESSION_BEGIN_INFO, .primaryViewConfigurationType = XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
        }));

        stage("frames");
        int64_t format = colorFormat(session);
        Eye eyes[eyeCount] = {createEye(session, views[0], format), createEye(session, views[1], format)};
        XrSpace space;
        CHECK(xrCreateReferenceSpace(session, &(XrReferenceSpaceCreateInfo){
            .type = XR_TYPE_REFERENCE_SPACE_CREATE_INFO, .referenceSpaceType = XR_REFERENCE_SPACE_TYPE_LOCAL,
            .poseInReferenceSpace = {.orientation = {.w = 1}},
        }, &space));
        submitFrames(instance, session, space, eyes, queue);

        stage("shutdown");
        CHECK(xrRequestExitSession(session));
        while ((state = pollState(instance, state)) != XR_SESSION_STATE_STOPPING) {
            [NSThread sleepForTimeInterval:0.01];
        }
        CHECK(xrEndSession(session));
        CHECK(xrDestroySpace(space));
        for (uint32_t i = 0; i < eyeCount; i++) {
            CHECK(xrDestroySwapchain(eyes[i].handle));
            free(eyes[i].images);
        }
        CHECK(xrDestroySession(session));
        CHECK(xrDestroyInstance(instance));
        stage("complete");
    }
    return 0;
}
