// OpenXR chooses the Vulkan adapter and supplies its required device extensions.
typedef XrSwapchainImageVulkanKHR SmokeImage;
typedef XrGraphicsBindingVulkanKHR SmokeBinding;
typedef SmokeBinding *SmokeQueue;
#define SMOKE_IMAGE_TYPE XR_TYPE_SWAPCHAIN_IMAGE_VULKAN_KHR
#define SMOKE_EXTENSION XR_KHR_VULKAN_ENABLE2_EXTENSION_NAME

static VkCommandPool pool;
static VkCommandBuffer cmd;
static VkQueue graphicsQueue;

static void vkCheck(VkResult result)
{
    if (result != VK_SUCCESS) {
        fprintf(stderr, "error=Vulkan result %d\n", result);
        exit(1);
    }
}

static SmokeBinding graphics(XrInstance instance, XrSystemId system)
{
    PFN_xrVoidFunction fn;
    SmokeBinding b = {.type = XR_TYPE_GRAPHICS_BINDING_VULKAN_KHR};
    CHECK(xrGetInstanceProcAddr(instance, "xrGetVulkanGraphicsRequirements2KHR", &fn));
    XrGraphicsRequirementsVulkanKHR req = {.type = XR_TYPE_GRAPHICS_REQUIREMENTS_VULKAN_KHR};
    CHECK(((PFN_xrGetVulkanGraphicsRequirements2KHR)fn)(instance, system, &req));
    VkApplicationInfo app = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .pApplicationName = "TXR smoke",
                             .apiVersion = VK_API_VERSION_1_2};
    if (req.minApiVersionSupported > XR_MAKE_VERSION(1, 2, 0)) fail("Runtime requires Vulkan newer than 1.2.");
    VkInstanceCreateInfo ici = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app};
    XrVulkanInstanceCreateInfoKHR xi = {.type = XR_TYPE_VULKAN_INSTANCE_CREATE_INFO_KHR, .systemId = system,
        .pfnGetInstanceProcAddr = vkGetInstanceProcAddr, .vulkanCreateInfo = &ici};
    VkResult result;
    CHECK(xrGetInstanceProcAddr(instance, "xrCreateVulkanInstanceKHR", &fn));
    CHECK(((PFN_xrCreateVulkanInstanceKHR)fn)(instance, &xi, &b.instance, &result));
    vkCheck(result);
    XrVulkanGraphicsDeviceGetInfoKHR get = {.type = XR_TYPE_VULKAN_GRAPHICS_DEVICE_GET_INFO_KHR,
        .systemId = system, .vulkanInstance = b.instance};
    CHECK(xrGetInstanceProcAddr(instance, "xrGetVulkanGraphicsDevice2KHR", &fn));
    CHECK(((PFN_xrGetVulkanGraphicsDevice2KHR)fn)(instance, &get, &b.physicalDevice));
    VkPhysicalDeviceProperties props;
    vkGetPhysicalDeviceProperties(b.physicalDevice, &props);
    printf("adapter=%s\n", props.deviceName);
    uint32_t count = 0;
    vkGetPhysicalDeviceQueueFamilyProperties(b.physicalDevice, &count, NULL);
    if (!count) fail("No Vulkan queue families.");
    VkQueueFamilyProperties families[count];
    vkGetPhysicalDeviceQueueFamilyProperties(b.physicalDevice, &count, families);
    while (b.queueFamilyIndex < count && !(families[b.queueFamilyIndex].queueFlags & VK_QUEUE_GRAPHICS_BIT))
        b.queueFamilyIndex++;
    if (b.queueFamilyIndex == count) fail("No Vulkan graphics queue.");
    float priority = 1;
    VkDeviceQueueCreateInfo qi = {.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueFamilyIndex = b.queueFamilyIndex, .queueCount = 1, .pQueuePriorities = &priority};
    VkDeviceCreateInfo di = {.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .queueCreateInfoCount = 1, .pQueueCreateInfos = &qi};
    XrVulkanDeviceCreateInfoKHR xd = {.type = XR_TYPE_VULKAN_DEVICE_CREATE_INFO_KHR, .systemId = system,
        .pfnGetInstanceProcAddr = vkGetInstanceProcAddr, .vulkanPhysicalDevice = b.physicalDevice, .vulkanCreateInfo = &di};
    CHECK(xrGetInstanceProcAddr(instance, "xrCreateVulkanDeviceKHR", &fn));
    CHECK(((PFN_xrCreateVulkanDeviceKHR)fn)(instance, &xd, &b.device, &result));
    vkCheck(result);
    vkGetDeviceQueue(b.device, b.queueFamilyIndex, 0, &graphicsQueue);
    VkCommandPoolCreateInfo pi = {.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        .queueFamilyIndex = b.queueFamilyIndex, .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT};
    vkCheck(vkCreateCommandPool(b.device, &pi, NULL, &pool));
    VkCommandBufferAllocateInfo ai = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool = pool, .commandBufferCount = 1, .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY};
    vkCheck(vkAllocateCommandBuffers(b.device, &ai, &cmd));
    return b;
}

static void clearEye(SmokeQueue queue, SmokeImage image, unsigned eye)
{
    (void)queue;
    vkCheck(vkBeginCommandBuffer(cmd, &(VkCommandBufferBeginInfo){
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT}));
    VkImageMemoryBarrier barrier = {.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
        .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED, .newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
        .dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT, .image = image.image,
        .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED, .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
        .subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1}};
    vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT,
                         0, 0, NULL, 0, NULL, 1, &barrier);
    VkClearColorValue color = {.float32 = {eye ? .1f : .6f, .2f, eye ? .6f : .1f, 1}};
    vkCmdClearColorImage(cmd, image.image, barrier.newLayout, &color, 1, &barrier.subresourceRange);
    barrier.oldLayout = barrier.newLayout;
    barrier.newLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    barrier.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
    barrier.dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;
    vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
                         0, 0, NULL, 0, NULL, 1, &barrier);
    vkCheck(vkEndCommandBuffer(cmd));
    VkSubmitInfo submit = {.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cmd};
    vkCheck(vkQueueSubmit(graphicsQueue, 1, &submit, VK_NULL_HANDLE));
    vkCheck(vkQueueWaitIdle(graphicsQueue));
}

static void destroyGraphics(SmokeQueue b)
{
    vkDestroyCommandPool(b->device, pool, NULL);
    vkDestroyDevice(b->device, NULL);
    vkDestroyInstance(b->instance, NULL);
}
