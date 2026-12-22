// Win64 OpenXR graphics binding and clear for the shared stereo workload.
typedef XrSwapchainImageD3D11KHR SmokeImage;
typedef XrGraphicsBindingD3D11KHR SmokeBinding;
typedef SmokeBinding *SmokeQueue;
#define SMOKE_IMAGE_TYPE XR_TYPE_SWAPCHAIN_IMAGE_D3D11_KHR
#define SMOKE_EXTENSION XR_KHR_D3D11_ENABLE_EXTENSION_NAME
static ID3D11DeviceContext *context;

static void hr(HRESULT result)
{
    if (FAILED(result)) {
        fprintf(stderr, "error=D3D11 HRESULT 0x%08lx\n", (unsigned long)result);
        exit(1);
    }
}

static SmokeBinding graphics(XrInstance instance, XrSystemId system)
{
    PFN_xrVoidFunction fn;
    CHECK(xrGetInstanceProcAddr(instance, "xrGetD3D11GraphicsRequirementsKHR", &fn));
    XrGraphicsRequirementsD3D11KHR req = {.type = XR_TYPE_GRAPHICS_REQUIREMENTS_D3D11_KHR};
    CHECK(((PFN_xrGetD3D11GraphicsRequirementsKHR)fn)(instance, system, &req));
    IDXGIFactory *factory;
    hr(CreateDXGIFactory(&IID_IDXGIFactory, (void **)&factory));
    IDXGIAdapter *adapter;
    for (UINT i = 0;; i++) {
        hr(IDXGIFactory_EnumAdapters(factory, i, &adapter));
        DXGI_ADAPTER_DESC desc;
        hr(IDXGIAdapter_GetDesc(adapter, &desc));
        if (!memcmp(&req.adapterLuid, &desc.AdapterLuid, sizeof(LUID))) {
            printf("adapter=%ls\n", desc.Description);
            break;
        }
        IDXGIAdapter_Release(adapter);
    }
    SmokeBinding binding = {.type = XR_TYPE_GRAPHICS_BINDING_D3D11_KHR};
    D3D_FEATURE_LEVEL level;
    hr(D3D11CreateDevice(adapter, D3D_DRIVER_TYPE_UNKNOWN, NULL, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                         NULL, 0, D3D11_SDK_VERSION, &binding.device, &level, &context));
    if (level < req.minFeatureLevel) fail("Insufficient D3D feature level.");
    IDXGIAdapter_Release(adapter);
    IDXGIFactory_Release(factory);
    return binding;
}

static void clearEye(SmokeQueue queue, SmokeImage image, unsigned eye)
{
    ID3D11RenderTargetView *view;
    hr(ID3D11Device_CreateRenderTargetView(queue->device, (ID3D11Resource *)image.texture, NULL, &view));
    float color[] = {eye ? .1f : .6f, .2f, eye ? .6f : .1f, 1};
    ID3D11DeviceContext_ClearRenderTargetView(context, view, color);
    ID3D11RenderTargetView_Release(view);
    ID3D11DeviceContext_Flush(context);
    hr(ID3D11Device_GetDeviceRemovedReason(queue->device));
}

static void destroyGraphics(SmokeQueue queue)
{
    ID3D11DeviceContext_Release(context);
    ID3D11Device_Release(queue->device);
}
