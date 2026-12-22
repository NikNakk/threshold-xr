// A bounded native OpenXR client for Threshold's simulator smoke test.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#if defined(TXR_VULKAN)
#define XR_USE_GRAPHICS_API_VULKAN
#include <vulkan/vulkan.h>
#include <unistd.h>
#define POOL
#define pauseBriefly() usleep(10000)
#elif defined(TXR_D3D11)
#define XR_USE_GRAPHICS_API_D3D11
#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#define POOL
#define pauseBriefly() Sleep(10)
#else
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#define XR_USE_GRAPHICS_API_METAL
#define POOL @autoreleasepool
#define pauseBriefly() [NSThread sleepForTimeInterval:0.01]
#endif
#include <openxr/openxr.h>
#include <openxr/openxr_platform.h>
#include <time.h>

#ifndef TXR_FRAME_COUNT
#define TXR_FRAME_COUNT 120
#endif
enum { eyeCount = 2, framesToSubmit = TXR_FRAME_COUNT };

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

#ifdef TXR_VULKAN
#include "Regression/VulkanSmoke.h"
#elif defined(TXR_D3D11)
#include "Regression/D3D11Smoke.h"
#else
typedef XrSwapchainImageMetalKHR SmokeImage;
typedef id<MTLCommandQueue> SmokeQueue;
#define SMOKE_IMAGE_TYPE XR_TYPE_SWAPCHAIN_IMAGE_METAL_KHR
#define SMOKE_EXTENSION XR_KHR_METAL_ENABLE_EXTENSION_NAME
#endif

static unsigned long long nowNs(void)
{
#ifdef TXR_D3D11
    LARGE_INTEGER ticks, frequency;
    QueryPerformanceCounter(&ticks);
    QueryPerformanceFrequency(&frequency);
    return ticks.QuadPart / frequency.QuadPart * 1000000000ULL +
           ticks.QuadPart % frequency.QuadPart * 1000000000ULL / frequency.QuadPart;
#else
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#endif
}

typedef struct {
    XrSwapchain handle;
    SmokeImage *images;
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
#ifdef TXR_VULKAN
        case VK_FORMAT_B8G8R8A8_UNORM:
        case VK_FORMAT_R8G8B8A8_UNORM:
        case VK_FORMAT_B8G8R8A8_SRGB:
        case VK_FORMAT_R8G8B8A8_SRGB:
#elif defined(TXR_D3D11)
        case DXGI_FORMAT_R8G8B8A8_UNORM:
        case DXGI_FORMAT_B8G8R8A8_UNORM:
#else
        case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatRGBA8Unorm_sRGB:
#endif
            return formats[i];
        }
    }
    fail("The runtime advertised no supported 8-bit RGBA or BGRA format.");
    return 0;
}

static Eye createEye(XrSession session, XrViewConfigurationView view, int64_t format)
{
    XrSwapchainCreateInfo info = {
        .type = XR_TYPE_SWAPCHAIN_CREATE_INFO,
        .usageFlags = XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT
#ifdef TXR_VULKAN
                    | XR_SWAPCHAIN_USAGE_TRANSFER_DST_BIT
#endif
                    ,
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
    for (uint32_t i = 0; i < count; i++) eye.images[i].type = SMOKE_IMAGE_TYPE;
    CHECK(xrEnumerateSwapchainImages(eye.handle, count, &count, (XrSwapchainImageBaseHeader *)eye.images));
    return eye;
}

static void renderEye(Eye eye, SmokeQueue queue, uint32_t index)
{
    uint32_t imageIndex = 0;
    CHECK(xrAcquireSwapchainImage(eye.handle, &(XrSwapchainImageAcquireInfo){
        .type = XR_TYPE_SWAPCHAIN_IMAGE_ACQUIRE_INFO
    }, &imageIndex));
    CHECK(xrWaitSwapchainImage(eye.handle, &(XrSwapchainImageWaitInfo){
        .type = XR_TYPE_SWAPCHAIN_IMAGE_WAIT_INFO, .timeout = 1000000000
    }));
#if defined(TXR_VULKAN) || defined(TXR_D3D11)
    clearEye(queue, eye.images[imageIndex], index);
#else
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
#endif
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

#ifdef TXR_REPLAY
#include "Regression/ReplaySmoke.h"
#define PROBE_SPACE XR_REFERENCE_SPACE_TYPE_STAGE
#else
#define PROBE_SPACE XR_REFERENCE_SPACE_TYPE_LOCAL
#endif

static void submitFrames(XrInstance instance, XrSession session, XrSpace space, Eye *eyes, SmokeQueue queue)
{
    XrSessionState state = XR_SESSION_STATE_READY;
    unsigned submitted = 0;
    while (submitted < framesToSubmit) {
        POOL {
            state = pollState(instance, state);
            if (state == XR_SESSION_STATE_STOPPING) fail("The session stopped before all stereo frames were submitted.");
            XrFrameState frame = {.type = XR_TYPE_FRAME_STATE};
#ifdef TXR_REPLAY
            __atomic_store_n(cursor, submitted, __ATOMIC_RELEASE);
#endif
            CHECK(xrWaitFrame(session, &(XrFrameWaitInfo){.type = XR_TYPE_FRAME_WAIT_INFO}, &frame));
            uint64_t start = nowNs();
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
#ifdef TXR_REPLAY
            if (frame.shouldRender && state == XR_SESSION_STATE_FOCUSED) {
                observeReplay(session, space, frame.predictedDisplayTime, submitted);
#else
            if (frame.shouldRender) {
#endif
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
                printf("submit_ns=%llu\n", nowNs() - start);
            }
        }
    }
}

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    POOL {
        stage("runtime");
        const char *extensions[] = {SMOKE_EXTENSION};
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
#if defined(TXR_VULKAN) || defined(TXR_D3D11)
        SmokeBinding binding = graphics(instance, system);
        SmokeQueue queue = &binding;
#else
        PFN_xrVoidFunction function = NULL;
        CHECK(xrGetInstanceProcAddr(instance, "xrGetMetalGraphicsRequirementsKHR", &function));
        XrGraphicsRequirementsMetalKHR requirements = {.type = XR_TYPE_GRAPHICS_REQUIREMENTS_METAL_KHR};
        CHECK(((PFN_xrGetMetalGraphicsRequirementsKHR)function)(instance, system, &requirements));
        id<MTLDevice> device = (__bridge id<MTLDevice>)requirements.metalDevice;
        SmokeQueue queue = [device newCommandQueue];
        if (!queue) fail("The runtime returned no usable Metal graphics device.");
        XrGraphicsBindingMetalKHR binding = {
            .type = XR_TYPE_GRAPHICS_BINDING_METAL_KHR, .commandQueue = (__bridge void *)queue,
        };
#endif
        XrSession session;
        CHECK(xrCreateSession(instance, &(XrSessionCreateInfo){
            .type = XR_TYPE_SESSION_CREATE_INFO, .next = &binding, .systemId = system,
        }, &session));
#ifdef TXR_REPLAY
        setupReplay(instance, session);
#endif
        XrViewConfigurationView views[eyeCount] = {
            {.type = XR_TYPE_VIEW_CONFIGURATION_VIEW}, {.type = XR_TYPE_VIEW_CONFIGURATION_VIEW}
        };
        uint32_t count;
        CHECK(xrEnumerateViewConfigurationViews(instance, system, XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
                                               eyeCount, &count, views));
        if (count != eyeCount) fail("The runtime did not advertise two stereo views.");
        XrSessionState state = XR_SESSION_STATE_UNKNOWN;
        while ((state = pollState(instance, state)) != XR_SESSION_STATE_READY) {
            pauseBriefly();
        }
        CHECK(xrBeginSession(session, &(XrSessionBeginInfo){
            .type = XR_TYPE_SESSION_BEGIN_INFO, .primaryViewConfigurationType = XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
        }));

        stage("frames");
        int64_t format = colorFormat(session);
        Eye eyes[eyeCount] = {createEye(session, views[0], format), createEye(session, views[1], format)};
        XrSpace space;
        CHECK(xrCreateReferenceSpace(session, &(XrReferenceSpaceCreateInfo){
            .type = XR_TYPE_REFERENCE_SPACE_CREATE_INFO, .referenceSpaceType = PROBE_SPACE,
            .poseInReferenceSpace = {.orientation = {.w = 1}},
        }, &space));
        submitFrames(instance, session, space, eyes, queue);

        stage("shutdown");
        CHECK(xrRequestExitSession(session));
        while ((state = pollState(instance, state)) != XR_SESSION_STATE_STOPPING) {
            pauseBriefly();
        }
        CHECK(xrEndSession(session));
        CHECK(xrDestroySpace(space));
        for (uint32_t i = 0; i < eyeCount; i++) {
            CHECK(xrDestroySwapchain(eyes[i].handle));
            free(eyes[i].images);
        }
#ifdef TXR_REPLAY
        closeReplay();
#endif
        CHECK(xrDestroySession(session));
#if defined(TXR_VULKAN) || defined(TXR_D3D11)
        destroyGraphics(queue);
#endif
        CHECK(xrDestroyInstance(instance));
        stage("complete");
    }
    return 0;
}
