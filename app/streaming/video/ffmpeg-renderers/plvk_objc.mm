#include "plvk.h"
#include "streaming/streamutils.h"

#define PL_LIBAV_IMPLEMENTATION 0
#include <libplacebo/utils/libav.h>

#include <SDL_syswm.h>

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>

#include <CoreVideo/CVPixelBuffer.h>
#include <CoreVideo/CVMetalTexture.h>

#include <vulkan/vulkan.h>
#include <vulkan/vulkan_metal.h>

void getMacPhysicalBackingScaleRatio(SDL_Window *window, double *scaleX, double *scaleY)
{
    @autoreleasepool {
        *scaleX = 1.0;
        *scaleY = 1.0;

        if (window == nullptr || ![NSThread isMainThread]) {
            return;
        }

        SDL_SysWMinfo wmInfo;
        SDL_VERSION(&wmInfo.version);
        if (!SDL_GetWindowWMInfo(window, &wmInfo) || wmInfo.subsystem != SDL_SYSWM_COCOA) {
            return;
        }

        NSWindow *nsWindow = wmInfo.info.cocoa.window;
        NSScreen *screen = nsWindow != nil ? nsWindow.screen : nil;
        if (screen == nil) {
            return;
        }

        // Direct-to-Display only engages in fullscreen on macOS. In windowed mode,
        // WindowServer always composites the CAMetalLayer into the virtual backing
        // store first and then scales it to the physical panel. Reducing drawableSize
        // below the backing store size in windowed mode forces WindowServer to upscale
        // the layer before downscaling it, causing jagged edges.
        const bool isFullscreen =
            (SDL_GetWindowFlags(window) & SDL_WINDOW_FULLSCREEN) != 0 ||
            (nsWindow.styleMask & NSWindowStyleMaskFullScreen) != 0 ||
            (nsWindow.parentWindow != nil &&
             (nsWindow.parentWindow.styleMask & NSWindowStyleMaskFullScreen) != 0);
        if (!isFullscreen) {
            return;
        }

        CGDirectDisplayID displayId =
            [[screen deviceDescription][@"NSScreenNumber"] unsignedIntValue];
        if (displayId == kCGNullDirectDisplay || CGDisplayIsInMirrorSet(displayId)) {
            return;
        }

        QSize nativeSize = StreamUtils::getMacNativeDisplaySize(displayId);
        if (nativeSize.width() <= 0 || nativeSize.height() <= 0) {
            return;
        }

        if (qRound(CGDisplayRotation(displayId)) % 180 != 0) {
            nativeSize.transpose();
        }

        CGDisplayModeRef currentMode = CGDisplayCopyDisplayMode(displayId);
        if (currentMode == nullptr) {
            return;
        }

        const size_t modeLogicalW = CGDisplayModeGetWidth(currentMode);
        const size_t modeLogicalH = CGDisplayModeGetHeight(currentMode);
        const size_t modePixelW = CGDisplayModeGetPixelWidth(currentMode);
        const size_t modePixelH = CGDisplayModeGetPixelHeight(currentMode);
        CGDisplayModeRelease(currentMode);

        const bool isHiDpiMode = (modePixelW > modeLogicalW) || (modePixelH > modeLogicalH);
        if (isHiDpiMode && modePixelW > 0 && modePixelH > 0 &&
            (modePixelW != static_cast<size_t>(nativeSize.width()) ||
             modePixelH != static_cast<size_t>(nativeSize.height()))) {
            *scaleX = static_cast<double>(nativeSize.width()) / static_cast<double>(modePixelW);
            *scaleY = static_cast<double>(nativeSize.height()) / static_cast<double>(modePixelH);
        }
    }
}

static id<MTLDevice> getVulkanMetalDevice(pl_vulkan vulkan)
{
    VkExportMetalDeviceInfoEXT metalDeviceInfo = {};
    metalDeviceInfo.sType = VK_STRUCTURE_TYPE_EXPORT_METAL_DEVICE_INFO_EXT;

    VkExportMetalObjectsInfoEXT exportInfo = {};
    exportInfo.sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT;
    exportInfo.pNext = &metalDeviceInfo;

    auto vkExportMetalObjectsEXT = (PFN_vkExportMetalObjectsEXT)(vulkan->get_proc_addr(vulkan->instance, "vkExportMetalObjectsEXT"));
    if (vkExportMetalObjectsEXT) {
        vkExportMetalObjectsEXT(vulkan->device, &exportInfo);
        return metalDeviceInfo.mtlDevice;
    }

    return nullptr;
}

MetalVulkanTextureFactory::MetalVulkanTextureFactory(pl_vulkan vulkan) :
    m_Vulkan(vulkan)
{
    id<MTLDevice> device = getVulkanMetalDevice(vulkan);
    if (!device) {
        return;
    }

    // Create the Metal texture cache for our CVPixelBuffers
    NSDictionary *textureAttributes = @{
        // NB: kCVMetalTextureUsage is documented as if it's a key used in the
        // cacheAttributes dictionary, but it is actually for textureAttributes
        // (as confirmed by Metal Validation failures for incorrect usages).
        (__bridge NSString *)kCVMetalTextureUsage : @(MTLTextureUsageShaderRead)
    };

    int err = CVMetalTextureCacheCreate(kCFAllocatorDefault, nullptr, device,
                                        (__bridge CFDictionaryRef)textureAttributes,
                                        (CVMetalTextureCacheRef *)&m_TextureCache);

    if (err != kCVReturnSuccess) {
        SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                     "CVMetalTextureCacheCreate() failed: %d",
                     err);
    }
}

MetalVulkanTextureFactory::~MetalVulkanTextureFactory()
{
    if (m_TextureCache) {
        CFRelease((CVMetalTextureCacheRef)m_TextureCache);
    }
}

bool MetalVulkanTextureFactory::mapVideoToolboxToPlacebo(const AVFrame *frame, pl_frame* mappedFrame)
{
    SDL_assert(frame->format == AV_PIX_FMT_VIDEOTOOLBOX);

    if (!m_TextureCache) {
        SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                     "Unable to map VT frames without Metal texture cache");
        return false;
    }

    CVPixelBufferRef pixBuf = (CVPixelBufferRef)(frame->data[3]);
    size_t planes = CVPixelBufferGetPlaneCount(pixBuf);

    // Map the AVFrame metadata into the pl_frame
    pl_frame_from_avframe(mappedFrame, frame);

    // Create Metal textures for the planes of the CVPixelBuffer
    mappedFrame->num_planes = 0;
    for (size_t i = 0; i < planes; i++) {
        MTLPixelFormat fmt;

        pl_tex_params texParams = {};
        texParams.w = CVPixelBufferGetWidthOfPlane(pixBuf, i);
        texParams.h = CVPixelBufferGetHeightOfPlane(pixBuf, i);
        texParams.sampleable = true;

        switch (CVPixelBufferGetPixelFormatType(pixBuf)) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
            fmt = (i == 0) ? MTLPixelFormatR8Unorm : MTLPixelFormatRG8Unorm;
            texParams.format = pl_find_named_fmt(m_Vulkan->gpu, (i == 0) ? "r8" : "rg8");
            break;

        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
            fmt = (i == 0) ? MTLPixelFormatR16Unorm : MTLPixelFormatRG16Unorm;
            texParams.format = pl_find_named_fmt(m_Vulkan->gpu, (i == 0) ? "r16" : "rg16");
            break;

        default:
            unmapVideoToolboxFromPlacebo(mappedFrame);
            SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                         "Unknown pixel format: %x",
                         CVPixelBufferGetPixelFormatType(pixBuf));
            return false;
        }

        CVMetalTextureRef cvTexture;
        CVReturn err = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, (CVMetalTextureCacheRef)m_TextureCache,
                                                                 pixBuf, nullptr, fmt, texParams.w, texParams.h, i,
                                                                 &cvTexture);
        if (err != kCVReturnSuccess) {
            unmapVideoToolboxFromPlacebo(mappedFrame);
            SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                         "CVMetalTextureCacheCreateTextureFromImage() failed: %d",
                         err);
            return false;
        }

        if (i == 0) {
            mappedFrame->planes[i].components = 1;
            mappedFrame->planes[i].component_mapping[0] = PL_CHANNEL_Y;
        }
        else {
            mappedFrame->planes[i].components = 2;
            mappedFrame->planes[i].component_mapping[0] = PL_CHANNEL_CB;
            mappedFrame->planes[i].component_mapping[1] = PL_CHANNEL_CR;
        }

        texParams.import_handle = PL_HANDLE_MTL_TEX;
        texParams.shared_mem.handle.handle = (__bridge void *)CVMetalTextureGetTexture(cvTexture);
        texParams.user_data = cvTexture;
        mappedFrame->planes[i].texture = pl_tex_create(m_Vulkan->gpu, &texParams);
        if (!mappedFrame->planes[i].texture) {
            CFRelease(cvTexture);
            unmapVideoToolboxFromPlacebo(mappedFrame);
            SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                         "pl_tex_create() failed");
            return false;
        }

        mappedFrame->num_planes++;
    }

    return true;
}

void MetalVulkanTextureFactory::unmapVideoToolboxFromPlacebo(pl_frame* mappedFrame)
{
    for (int i = 0; i < mappedFrame->num_planes; i++) {
        auto cvTexture = (CVMetalTextureRef)mappedFrame->planes[i].texture->params.user_data;
        pl_tex_destroy(m_Vulkan->gpu, &mappedFrame->planes[i].texture);
        CFRelease(cvTexture);
    }
}
