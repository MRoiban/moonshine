// Avoid conflict between AVFoundation and
// libavutil both defining AVMediaType
#define AVMediaType AVMediaType_FFmpeg
#include "vt.h"
#include "vt_metal_sizing.h"
#include "pacer/displaylink_source.h"
#include "pacer/mainthreadcall.h"
#undef AVMediaType

#include "imgui.h"
//#include "imgui_impl_osx.h"
#include "imgui_impl_sdl2.h"
#include "imgui_impl_metal.h"
#include "implot.h"

#include <algorithm>
#include "SDL_compat.h"
#include <SDL_syswm.h>
#include <Limelight.h>
#include "streaming/session.h"
#include "streaming/streamutils.h"
#include "framepacing/framequeue.h"
#include "framepacing/framepacer.h"
#include "path.h"
#include "imgui/devui.h"
#include "imgui/imgui_plots.h"
#include "streaming/stats.h"

#import <Cocoa/Cocoa.h>
#import <VideoToolbox/VideoToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <dispatch/dispatch.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/QuartzCore.h>

extern "C" {
    #include <libavutil/pixdesc.h>
}

struct CscParams
{
    simd_half3x3 matrix;
    simd_half3 offsets;
};

struct ParamBuffer
{
    CscParams cscParams;
    simd_half2 chromaOffset;
    simd_half1 bitnessScaleFactor;
};

struct Vertex
{
    simd_float4 position;
    simd_float2 texCoord;
};

// tracks in-flight frames and present-to-display latency
// Note that these are in seconds
struct PresentedFrameInfo
{
    int presentMode;
    int pacingMode;
    CFTimeInterval submittedPresentTime;
    CFTimeInterval atTime;
    CFTimeInterval afterMinimumDuration;
    CFTimeInterval vsyncDeadline;
    bool late;

    float currentEDR;
    float maxPotentialEDR;
    float maxReferenceEDR;
    float referenceWhite;
    float maxNits;
};

// store any data used by present callbacks in something other than the VTMetalRenderer object.
// If we don't do this, we can crash during destruction.
struct PresentCallbackState
{
    std::atomic<bool> stopping{false};

    std::atomic<double> lastPresented{0.0};
    std::atomic<double> averageGPUTime{1.0 / 240.0};
};

// Destruction-safe gate for non-blocking main-thread layer sizing syncs.
struct LayerSyncState
{
    std::mutex mutex;
    bool stopped = false;
    std::atomic<bool> syncPending{false};
};

// https://developer.apple.com/library/archive/documentation/3DDrawing/Conceptual/MTLBestPracticesGuide/TripleBuffering.html
// https://developer.apple.com/documentation/metal/synchronizing-cpu-and-gpu-work?language=objc
#define MAX_FRAMES_IN_FLIGHT 3

#define MAX_VIDEO_PLANES 3

class VTMetalRenderer;
@interface VTMetalObserver : NSObject

- (id)initWithRenderer:(VTMetalRenderer *)renderer forWindow:(NSWindow *)window;
- (void)stop;

@end

class VTMetalRenderer : public VTBaseRenderer
{
public:
    VTMetalRenderer(bool hwAccel)
        : VTBaseRenderer(RendererType::VTMetal),
          m_HwAccel(hwAccel),
          m_Window(nullptr),
          m_HwContext(nullptr),
          m_MetalLayer(nullptr),
          m_TextureCache(nullptr),
          m_CVMetalTextures{},
          m_Activity(nullptr),
          m_CscParamsBuffer(nullptr),
          m_VideoVertexBuffer(nullptr),
          m_OverlayTextures{},
          m_OverlayLock(0),
          m_RenderPassDescriptor(nullptr),
          m_VideoPipelineState(nullptr),
          m_OverlayPipelineState(nullptr),
          m_ShaderLibrary(nullptr),
          m_CommandQueue(nullptr),
          m_CommandBuffer{},
          m_CurrentBuffer(0),
          m_SwMappingTextures{},
          m_MetalView(nullptr),
          m_LastFrameWidth(-1),
          m_LastFrameHeight(-1),
          m_LastDrawableWidth(-1),
          m_LastDrawableHeight(-1),
          m_IsFullScreen(false),
          m_ProMotionAllowsVRR(false),
          m_UsePTSForVRR(false),
          m_UseEDR(true),
          m_NeedNewDrawable(false),
          m_ShowMetalHUD(false),
          m_MaxPotentialEDR(1.0),
          m_CurrentEDR{1.0},
          m_MaxReferenceEDR(1.0),
          m_ReferenceWhite(203.0f), // 100.0f on displays in reference mode
          m_RequestedPresentMode(StreamingPreferences::PRESENT_AUTO),
          m_MinRefreshInterval(1.0f / 60),
          m_MaxRefreshInterval(1.0f / 60),
          m_SupportsVRR{false},
          m_IsPaused{false},
          m_IsVsync{true},
          m_VsyncTimestamp{0.0},
          m_VsyncDeadline{0.0},
          m_Observer(nil),
          m_IsGPUCapturing(false),
          m_Drawable(nil)
    {
        StreamingPreferences *prefs = StreamingPreferences::get();
        int maxFramesInFlight = std::clamp(SDL_min(prefs->vtMetalFramesInFlight, MAX_FRAMES_IN_FLIGHT), 2, 3);
        m_MaxFramesInFlight.store(maxFramesInFlight);
        m_PresentState = std::make_shared<PresentCallbackState>();
        m_LayerSyncState = std::make_shared<LayerSyncState>();
        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Metal renderer using MaxFramesInFlight=%d", maxFramesInFlight);
   }

    virtual ~VTMetalRenderer() override
    { @autoreleasepool {
        m_PresentState->stopping.store(true);
        if (m_LayerSyncState) {
            std::lock_guard<std::mutex> lock(m_LayerSyncState->mutex);
            m_LayerSyncState->stopped = true;
        }

        // Handlers retain only PresentCallbackState, never this renderer. A
        // drawable may never be presented (hidden/aborted), so waiting for its
        // presented handler here can hang forever during window destruction.

        // hide Metal HUD so it doesn't appear over the Qt UI
        showMetalHud(false);

        if (m_HwContext != nullptr) {
            av_buffer_unref(&m_HwContext);
        }

        if (m_Observer != nil) {
            [m_Observer stop];
            [m_Observer release];
            m_Observer = nil;
        }

        if (m_CscParamsBuffer != nullptr) {
            [m_CscParamsBuffer release];
        }

        if (m_VideoVertexBuffer != nullptr) {
            [m_VideoVertexBuffer release];
        }

        if (m_RenderPassDescriptor != nullptr) {
            [m_RenderPassDescriptor release];
        }

        if (m_VideoPipelineState != nullptr) {
            [m_VideoPipelineState release];
        }

        for (int i = 0; i < Overlay::OverlayMax; i++) {
            if (m_OverlayTextures[i] != nullptr) {
                [m_OverlayTextures[i] release];
            }
        }

        for (int i = 0; i < MAX_FRAMES_IN_FLIGHT; i++) {
            for (int j = 0; j < MAX_VIDEO_PLANES; j++) {
                if (m_CVMetalTextures[i][j] != nullptr) {
                    CFRelease(m_CVMetalTextures[i][j]);
                    m_CVMetalTextures[i][j] = nullptr;
                }
                if (m_SwMappingTextures[i][j] != nullptr) {
                    [m_SwMappingTextures[i][j] release];
                }
            }
        }

        if (m_Drawable != nullptr) {
            [m_Drawable release];
            m_Drawable = nullptr;
        }

        for (int i = 0; i < MAX_FRAMES_IN_FLIGHT; i++) {
            if (m_CommandBuffer[i] != nullptr) {
                [m_CommandBuffer[i] release];
                m_CommandBuffer[i] = nullptr;
            }
        }

        if (m_OverlayPipelineState != nullptr) {
            [m_OverlayPipelineState release];
        }

        if (m_ShaderLibrary != nullptr) {
            [m_ShaderLibrary release];
        }

        if (m_CommandQueue != nullptr) {
            [m_CommandQueue release];
        }

        if (m_TextureCache != nullptr) {
            CFRelease(m_TextureCache);
        }

        if (m_MetalView != nullptr) {
            SDL_Metal_DestroyView(m_MetalView);
        }

        // Reduce our process priority
        // if (m_Activity != nullptr) {
        //     [[NSProcessInfo processInfo] endActivity:m_Activity];
        //     [m_Activity release];
        //     m_Activity = nullptr;
        //     SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Ending macOS latency-critical activity.");
        // }
    }}

#ifndef IMGUI_DISABLE
    virtual void ImGui_initBackend() override
    {
        ImGui_ImplMetal_Init(m_MetalLayer.device);
        ImGui_ImplSDL2_InitForMetal(m_Window);
        m_ImGuiWasActive = false;
        m_DevUIWasVisible = false;
        m_ImGuiAcceptingEvents = true;
        m_LastImGuiOutputFormat = -1;
    }

    virtual void ImGui_deinitBackend() override
    {
        ImGui_ImplMetal_Shutdown();
        ImGui_ImplSDL2_Shutdown();
    }
#endif

    void showMetalHud(bool visible)
    {
        if (![NSThread isMainThread]) {
            m_MainThreadCall.run([this, visible] { showMetalHud(visible); });
            return;
        }
        if (!m_MetalLayer) {
            return;
        }

        if (@available(macOS 13.0, *)) {
            // Layer properties use different keys from the process-wide
            // MTL_HUD_* environment variables. Keep the system layout, which
            // includes the direct/composited indicator alongside layer size.
            m_MetalLayer.developerHUDProperties = @{
                @"mode": visible ? @"main" : @"disabled",
                @"logging": @"disabled"
            };
        }
    }

    virtual void prepareToStop() override
    {
        if (m_LayerSyncState) {
            std::lock_guard<std::mutex> lock(m_LayerSyncState->mutex);
            m_LayerSyncState->stopped = true;
        }
        m_MainThreadCall.stop();
    }

    virtual bool isRenderThreadSupported() override {
        return true;
    }

    virtual bool isVsyncEnabled() override {
        return m_IsVsync.load();
    }

    bool prefersEarliestPresentation() const override
    {
        return m_EarliestPresent && m_IsVsync.load() &&
               (m_RequestedPresentMode == StreamingPreferences::PRESENT_FIXED ||
                (m_RequestedPresentMode == StreamingPreferences::PRESENT_AUTO && !m_SupportsVRR.load()));
    }

    bool updateVideoRegionSizeForFrame(AVFrame* frame, int drawableWidth, int drawableHeight)
    {
        if (drawableWidth <= 0 || drawableHeight <= 0) {
            SDL_Metal_GetDrawableSize(m_Window, &drawableWidth, &drawableHeight);
        }
        if (drawableWidth <= 0 || drawableHeight <= 0) {
            return false;
        }

        // Check if anything has changed since the last vertex buffer upload
        if (m_VideoVertexBuffer &&
                frame->width == m_LastFrameWidth && frame->height == m_LastFrameHeight &&
                drawableWidth == m_LastDrawableWidth && drawableHeight == m_LastDrawableHeight) {
            // Nothing to do
            return true;
        }

        // Determine the correct scaled size for the video region
        SDL_Rect src, dst;
        src.x = src.y = 0;
        src.w = frame->width;
        src.h = frame->height;
        dst.x = dst.y = 0;
        dst.w = drawableWidth;
        dst.h = drawableHeight;
        StreamUtils::scaleSourceToDestinationSurface(&src, &dst);

        // Convert screen space to normalized device coordinates
        SDL_FRect renderRect;
        StreamUtils::screenSpaceToNormalizedDeviceCoords(&dst, &renderRect, drawableWidth, drawableHeight);

        Vertex verts[] =
        {
            { { renderRect.x, renderRect.y, 0.0f, 1.0f }, { 0.0f, 1.0f } },
            { { renderRect.x, renderRect.y+renderRect.h, 0.0f, 1.0f }, { 0.0f, 0} },
            { { renderRect.x+renderRect.w, renderRect.y, 0.0f, 1.0f }, { 1.0f, 1.0f} },
            { { renderRect.x+renderRect.w, renderRect.y+renderRect.h, 0.0f, 1.0f }, { 1.0f, 0} },
        };

        [m_VideoVertexBuffer release];
        auto bufferOptions = MTLCPUCacheModeWriteCombined | (m_MetalLayer.device.hasUnifiedMemory ? MTLResourceStorageModeShared : MTLResourceStorageModeManaged);
        m_VideoVertexBuffer = [m_MetalLayer.device newBufferWithBytes:verts length:sizeof(verts) options:bufferOptions];
        if (!m_VideoVertexBuffer) {
            SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                         "Failed to create video vertex buffer");
            return false;
        }

        m_LastFrameWidth = frame->width;
        m_LastFrameHeight = frame->height;
        m_LastDrawableWidth = drawableWidth;
        m_LastDrawableHeight = drawableHeight;

        return true;
    }

    int getFramePlaneCount(AVFrame* frame)
    {
        if (frame->format == AV_PIX_FMT_VIDEOTOOLBOX) {
            return CVPixelBufferGetPlaneCount((CVPixelBufferRef)frame->data[3]);
        }
        else {
            return av_pix_fmt_count_planes((AVPixelFormat)frame->format);
        }
    }

    int getBitnessScaleFactor(AVFrame* frame)
    {
        if (frame->format == AV_PIX_FMT_VIDEOTOOLBOX) {
            // VideoToolbox frames never require scaling
            return 1;
        }
        else {
            const AVPixFmtDescriptor* formatDesc = av_pix_fmt_desc_get((AVPixelFormat)frame->format);
            if (!formatDesc) {
                // This shouldn't be possible but handle it anyway
                SDL_assert(formatDesc);
                return 1;
            }

            // This assumes plane 0 is exclusively the Y component
            SDL_assert(formatDesc->comp[0].step == 1 || formatDesc->comp[0].step == 2);
            int shift = (formatDesc->comp[0].step * 8) - formatDesc->comp[0].depth;
            return 1 << shift;
        }
    }

    bool updateColorSpaceForFrame(AVFrame* frame)
    {
        if (!hasFrameFormatChanged(frame) && !m_HdrMetadataChanged) {
            return true;
        }

        int colorspace = getFrameColorspace(frame);
        CGColorSpaceRef newColorSpace;
        MTLPixelFormat newPixelFormat;
        ParamBuffer paramBuffer;

        switch (colorspace) {
        case COLORSPACE_REC_709:
            newColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceITUR_709);
            newPixelFormat = MTLPixelFormatBGRA8Unorm;
            break;
        case COLORSPACE_REC_2020:
            newPixelFormat = MTLPixelFormatBGR10A2Unorm;
            if (frame->color_trc == AVCOL_TRC_SMPTE2084) {
                // https://developer.apple.com/documentation/metal/hdr_content/using_color_spaces_to_display_hdr_content
                newColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_PQ);
            }
            else {
                newColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2020);
            }
            break;
        default:
        case COLORSPACE_REC_601:
            newColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            newPixelFormat = MTLPixelFormatBGRA8Unorm;
            break;
        }

        std::array<float, 9> cscMatrix;
        std::array<float, 3> yuvOffsets;
        std::array<float, 2> chromaOffset;
        getFramePremultipliedCscConstants(frame, cscMatrix, yuvOffsets);
        getFrameChromaCositingOffsets(frame, chromaOffset);

        paramBuffer.cscParams.matrix = simd_matrix(simd_make_half3(cscMatrix[0], cscMatrix[3], cscMatrix[6]),
                                                   simd_make_half3(cscMatrix[1], cscMatrix[4], cscMatrix[7]),
                                                   simd_make_half3(cscMatrix[2], cscMatrix[5], cscMatrix[8]));
        paramBuffer.cscParams.offsets = simd_make_half3(yuvOffsets[0],
                                                        yuvOffsets[1],
                                                        yuvOffsets[2]);
        paramBuffer.chromaOffset = simd_make_half2(chromaOffset[0],
                                                   chromaOffset[1]);

        // Upstream always sets EDRMetadata for PQ content; the DevUI can disable it.
        // Apple documents EDR as requiring linear MTLPixelFormatRGBA16Float, but it
        // also works with MTLPixelFormatBGR10A2Unorm and the PQ colorspace, which
        // matches Moonlight 6.2's rendering.
        CAEDRMetadata* edrMetadata = nil;
        if (m_UseEDR && frame->color_trc == AVCOL_TRC_SMPTE2084) {
            // MDCV contains min/max values from the host
            // The user can override this if they want to
            if (m_OverrideNits) {
                SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                            "EDR tone-mapping is enabled using user-selected min/max nits %.4f/%.2f, referenceWhite %.2f",
                            m_MinNits, m_MaxNits, m_ReferenceWhite);
                edrMetadata = [CAEDRMetadata HDR10MetadataWithMinLuminance:m_MinNits
                                                                           maxLuminance:m_MaxNits
                                                                     opticalOutputScale:m_ReferenceWhite];
            }
            else if (m_MasteringDisplayColorVolume != nullptr) {
                SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                            "EDR tone-mapping is enabled using MasteringDisplayColorVolume from host: min/max nits %.4f/%.2f, referenceWhite %.2f",
                            m_MinNits, m_MaxNits, m_ReferenceWhite);
                edrMetadata = [CAEDRMetadata HDR10MetadataWithDisplayInfo:(__bridge NSData*)m_MasteringDisplayColorVolume
                                                                           contentInfo:(__bridge NSData*)m_ContentLightLevelInfo
                                                                    opticalOutputScale:m_ReferenceWhite];
            }
        }

        // Set the new colorspace and pixelFormat, must be done on main thread
        // or we risk a "Deleted thread with uncommitted CATransaction" error when the render thread exits
        bool pixelFormatChanged = m_MetalLayer.pixelFormat != newPixelFormat;
        bool applied = m_MainThreadCall.run([this, newPixelFormat, newColorSpace, edrMetadata] {
            m_MetalLayer.EDRMetadata = edrMetadata;
            m_MetalLayer.pixelFormat = newPixelFormat;
            m_MetalLayer.colorspace = newColorSpace;
        });
        if (!applied) {
            CGColorSpaceRelease(newColorSpace);
            return false;
        }

        // Get a new drawable if the pixel format was changed
        if (pixelFormatChanged || m_NeedNewDrawable) {
            nextDrawable(true); // force a new drawable
            m_NeedNewDrawable = false;
        }

        paramBuffer.bitnessScaleFactor = getBitnessScaleFactor(frame);

        // The CAMetalLayer retains the CGColorSpace
        CGColorSpaceRelease(newColorSpace);

        // Create the new colorspace parameter buffer for our fragment shader
        [m_CscParamsBuffer release];
        auto bufferOptions = MTLCPUCacheModeWriteCombined | (m_MetalLayer.device.hasUnifiedMemory ? MTLResourceStorageModeShared : MTLResourceStorageModeManaged);
        m_CscParamsBuffer = [m_MetalLayer.device newBufferWithBytes:(void*)&paramBuffer length:sizeof(paramBuffer) options:bufferOptions];
        if (!m_CscParamsBuffer) {
            SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                         "Failed to create CSC parameters buffer");
            return false;
        }

        int planes = getFramePlaneCount(frame);
        SDL_assert(planes == 2 || planes == 3);

        NSError* error = nil;
        MTLRenderPipelineDescriptor *pipelineDesc = [[MTLRenderPipelineDescriptor new] autorelease];
        pipelineDesc.vertexFunction = [[m_ShaderLibrary newFunctionWithName:@"vs_draw"] autorelease];

        if (m_MetalLayer.pixelFormat == MTLPixelFormatRGBA16Float) {
            // Linear shader with tonemapping
            pipelineDesc.fragmentFunction = [[m_ShaderLibrary newFunctionWithName:planes == 2 ? @"ps_draw_linear" : @"ps_draw_linear_triplanar"] autorelease];
        }
        else {
            pipelineDesc.fragmentFunction = [[m_ShaderLibrary newFunctionWithName:planes == 2 ? @"ps_draw_biplanar" : @"ps_draw_triplanar"] autorelease];
        }
        pipelineDesc.colorAttachments[0].pixelFormat = m_MetalLayer.pixelFormat;
        [m_VideoPipelineState release];
        m_VideoPipelineState = [m_MetalLayer.device newRenderPipelineStateWithDescriptor:pipelineDesc error:&error];
        if (!m_VideoPipelineState) {
            SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                         "Failed to create video pipeline state: %s", error.localizedDescription.UTF8String);
            return false;
        }

        pipelineDesc = [[MTLRenderPipelineDescriptor new] autorelease];
        pipelineDesc.vertexFunction = [[m_ShaderLibrary newFunctionWithName:@"vs_draw"] autorelease];
        pipelineDesc.fragmentFunction = [[m_ShaderLibrary newFunctionWithName:@"ps_draw_rgb"] autorelease];
        pipelineDesc.colorAttachments[0].pixelFormat = m_MetalLayer.pixelFormat;
        pipelineDesc.colorAttachments[0].blendingEnabled = YES;
        pipelineDesc.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
        pipelineDesc.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
        pipelineDesc.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        pipelineDesc.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorSourceAlpha;
        pipelineDesc.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        pipelineDesc.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        [m_OverlayPipelineState release];
        m_OverlayPipelineState = [m_MetalLayer.device newRenderPipelineStateWithDescriptor:pipelineDesc error:&error];
        if (!m_OverlayPipelineState) {
            SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                         "Failed to create overlay pipeline state: %s", error.localizedDescription.UTF8String);
            return false;
        }

        m_HdrMetadataChanged = false;
        return true;
    }

    id<MTLTexture> mapPlaneForSoftwareFrame(AVFrame* frame, int planeIndex)
    {
        const AVPixFmtDescriptor* formatDesc = av_pix_fmt_desc_get((AVPixelFormat)frame->format);
        if (!formatDesc) {
            // This shouldn't be possible but handle it anyway
            SDL_assert(formatDesc);
            return nil;
        }

        SDL_assert(planeIndex < MAX_VIDEO_PLANES);

        NSUInteger planeWidth = planeIndex ? AV_CEIL_RSHIFT(frame->width, formatDesc->log2_chroma_w) : frame->width;
        NSUInteger planeHeight = planeIndex ? AV_CEIL_RSHIFT(frame->height, formatDesc->log2_chroma_h) : frame->height;

        auto texture = m_SwMappingTextures[m_CurrentBuffer][planeIndex];

        // Recreate the texture if the plane size changes
        if (texture && (texture.width != planeWidth || texture.height != planeHeight)) {
            [texture release];
            texture = nil;
        }

        if (!texture) {
            MTLPixelFormat metalFormat;

            switch (formatDesc->comp[planeIndex].step) {
            case 1:
                metalFormat = MTLPixelFormatR8Unorm;
                break;
            case 2:
                metalFormat = MTLPixelFormatR16Unorm;
                break;
            default:
                SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                             "Unhandled plane step: %d (plane: %d)",
                             formatDesc->comp[planeIndex].step,
                             planeIndex);
                SDL_assert(false);
                return nil;
            }

            auto texDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:metalFormat
                                                                              width:planeWidth
                                                                             height:planeHeight
                                                                          mipmapped:NO];
            texDesc.cpuCacheMode = MTLCPUCacheModeWriteCombined;
            texDesc.storageMode = m_MetalLayer.device.hasUnifiedMemory ? MTLStorageModeShared : MTLStorageModeManaged;
            texDesc.usage = MTLTextureUsageShaderRead;

            texture = [m_MetalLayer.device newTextureWithDescriptor:texDesc];
            if (!texture) {
                SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                             "Failed to allocate software frame texture");
                return nil;
            }
            m_SwMappingTextures[m_CurrentBuffer][planeIndex] = texture;
        }

        [texture replaceRegion:MTLRegionMake2D(0, 0, planeWidth, planeHeight)
                   mipmapLevel:0
                     withBytes:frame->data[planeIndex]
                   bytesPerRow:frame->linesize[planeIndex]];

        return texture;
    }

    bool createTexturesFromFrame(AVFrame* frame)
    {
        SDL_assert(frame->format == AV_PIX_FMT_VIDEOTOOLBOX);

        CVPixelBufferRef pixBuf = reinterpret_cast<CVPixelBufferRef>(frame->data[3]);
        size_t planes = getFramePlaneCount(frame);

        // Create Metal textures for the planes of the CVPixelBuffer
        for (size_t i = 0; i < planes; i++) {
            MTLPixelFormat fmt;

            switch (CVPixelBufferGetPixelFormatType(pixBuf)) {
            case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange:
            case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            case kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
                fmt = (i == 0) ? MTLPixelFormatR8Unorm : MTLPixelFormatRG8Unorm;
                break;

            case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
            case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
            case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
                fmt = (i == 0) ? MTLPixelFormatR16Unorm : MTLPixelFormatRG16Unorm;
                break;

            default:
                SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                             "Unknown pixel format: %x",
                             CVPixelBufferGetPixelFormatType(pixBuf));
                return false;
            }

            if (m_CVMetalTextures[m_CurrentBuffer][i] != nil) {
                // release previous texture
                CFRelease(m_CVMetalTextures[m_CurrentBuffer][i]);
                m_CVMetalTextures[m_CurrentBuffer][i] = nullptr;
            }

            CVReturn err = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, m_TextureCache, pixBuf, nullptr, fmt,
                                                                     CVPixelBufferGetWidthOfPlane(pixBuf, i),
                                                                     CVPixelBufferGetHeightOfPlane(pixBuf, i),
                                                                     i,
                                                                     &m_CVMetalTextures[m_CurrentBuffer][i]);
            if (err != kCVReturnSuccess) {
                SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                             "CVMetalTextureCacheCreateTextureFromImage() failed: %d",
                             err);
                return false;
            }
        }

        return true;
    }

    bool testRenderFrame(AVFrame *frame) override
    { @autoreleasepool {
        if (frame->format == AV_PIX_FMT_VIDEOTOOLBOX) {
            size_t planes = getFramePlaneCount(frame);
            SDL_assert(planes <= MAX_VIDEO_PLANES);

            // Test that we can actually create Metal textures from the CVPixelBufferRef
            if (!createTexturesFromFrame(frame)) {
                return false;
            }
        }
        else {
            // Mapping software frames should always work
        }

        return true;
    }}

    // Caller frees frame after we return
    virtual void renderFrameIntoDrawable(AVFrame* frame, id<CAMetalDrawable> drawable)
    { @autoreleasepool {
        size_t planes = getFramePlaneCount(frame);
        SDL_assert(planes <= MAX_VIDEO_PLANES);

        if (frame->format == AV_PIX_FMT_VIDEOTOOLBOX) {
            if (!createTexturesFromFrame(frame)) {
                return;
            }
        }

        m_RenderPassDescriptor.colorAttachments[0].texture = drawable.texture;
        auto commandBuffer = getCommandBuffer();
        auto renderEncoder = [commandBuffer renderCommandEncoderWithDescriptor:m_RenderPassDescriptor];
        if (!renderEncoder) {
            m_RenderPassDescriptor.colorAttachments[0].texture = nil;
            [m_CommandBuffer[m_CurrentBuffer] release];
            m_CommandBuffer[m_CurrentBuffer] = nil;
            return;
        }

        // Bind textures and buffers then draw the video region
        [renderEncoder setRenderPipelineState:m_VideoPipelineState];
        if (frame->format == AV_PIX_FMT_VIDEOTOOLBOX) {
            for (size_t i = 0; i < planes; i++) {
                [renderEncoder setFragmentTexture:CVMetalTextureGetTexture(m_CVMetalTextures[m_CurrentBuffer][i]) atIndex:i];
            }
        }
        else {
            for (size_t i = 0; i < planes; i++) {
                [renderEncoder setFragmentTexture:mapPlaneForSoftwareFrame(frame, i) atIndex:i];
            }
        }
        [renderEncoder setVertexBuffer:m_VideoVertexBuffer offset:0 atIndex:0];
        if (m_MetalLayer.pixelFormat == MTLPixelFormatRGBA16Float) {
            float currentEDR = m_CurrentEDR.load();
            [renderEncoder setFragmentBytes:&currentEDR length:sizeof(float) atIndex:1];
            [renderEncoder setFragmentBytes:&m_ReferenceWhite length:sizeof(float) atIndex:2];
            [renderEncoder setFragmentBytes:&m_MaxNits length:sizeof(float) atIndex:3];
        }
        [renderEncoder setFragmentBuffer:m_CscParamsBuffer offset:0 atIndex:0];
        [renderEncoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];

        // Now draw any overlays that are enabled
        const int drawableWidth = static_cast<int>(drawable.texture.width);
        const int drawableHeight = static_cast<int>(drawable.texture.height);
        int overlaySpaceWidth = drawableWidth;
        int overlaySpaceHeight = drawableHeight;
        VtMetalSizing::selectOverlayCoordinateSpace(
            m_LayerReducedActive.load(std::memory_order_relaxed),
            m_BackingWidth.load(std::memory_order_relaxed),
            m_BackingHeight.load(std::memory_order_relaxed),
            drawableWidth,
            drawableHeight,
            overlaySpaceWidth,
            overlaySpaceHeight);

        for (int i = 0; i < Overlay::OverlayMax; i++) {
            id<MTLTexture> overlayTexture = nullptr;

            // Try to acquire a reference on the overlay texture
            SDL_AtomicLock(&m_OverlayLock);
            overlayTexture = [m_OverlayTextures[i] retain];
            SDL_AtomicUnlock(&m_OverlayLock);

            if (overlayTexture) {
                SDL_FRect renderRect = {};
                if (i == Overlay::OverlayStatusUpdate) {
                    // Bottom Left
                    renderRect.x = 0;
                    renderRect.y = 0;
                }
                else if (i == Overlay::OverlayDebug) {
                    // Top left
                    renderRect.x = 0;
                    renderRect.y = overlaySpaceHeight - overlayTexture.height;
                }

                renderRect.w = overlayTexture.width;
                renderRect.h = overlayTexture.height;

                // Convert screen space to normalized device coordinates
                StreamUtils::screenSpaceToNormalizedDeviceCoords(&renderRect, overlaySpaceWidth, overlaySpaceHeight);

                Vertex verts[] =
                {
                    { { renderRect.x, renderRect.y, 0.0f, 1.0f }, { 0.0f, 1.0f } },
                    { { renderRect.x, renderRect.y+renderRect.h, 0.0f, 1.0f }, { 0.0f, 0} },
                    { { renderRect.x+renderRect.w, renderRect.y, 0.0f, 1.0f }, { 1.0f, 1.0f} },
                    { { renderRect.x+renderRect.w, renderRect.y+renderRect.h, 0.0f, 1.0f }, { 1.0f, 0} },
                };

                [renderEncoder setRenderPipelineState:m_OverlayPipelineState];
                [renderEncoder setFragmentTexture:overlayTexture atIndex:0];
                [renderEncoder setVertexBytes:verts length:sizeof(verts) atIndex:0];
                [renderEncoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];

                [overlayTexture release];
            }
        }

#ifndef IMGUI_DISABLE
        // avoid a crash at shutdown due to ImGui calling SDL
        // TODO; refactor this out to a parent class
        if (!FramePacer::instance().stopping()) {
            const bool devUIVisible = DevUISettings::instance().IsVisible();
            const bool showGraphs = Stats::instance().GetShowGraphs();
            const bool imguiActive = devUIVisible || showGraphs;

            if (imguiActive || m_ImGuiWasActive) {
                // SDL window/cursor updates run on main; only Metal and ImGui run here.
                SDL_Event event = {};
                event.type = SDL_USEREVENT;
                event.user.code = SDL_CODE_IMGUI_NEW_FRAME;
                SDL_PushEvent(&event);
                std::lock_guard<std::mutex> lock(ImGuiPlots::instance().contextMutex());
                if (ImGui::GetCurrentContext()) {
                    ImGuiIO& io = ImGui::GetIO();
                    if (imguiActive && !m_ImGuiAcceptingEvents) {
                        io.ClearEventsQueue();
                        io.SetAppAcceptingEvents(true);
                        m_ImGuiAcceptingEvents = true;
                    }

                    // Keep ImGui logical DisplaySize (and SDL mouse mapping) unchanged while
                    // matching FramebufferScale to the actual Metal drawable texture size.
                    VtMetalSizing::computeImGuiFramebufferScale(
                        io.DisplaySize.x,
                        io.DisplaySize.y,
                        drawableWidth,
                        drawableHeight,
                        io.DisplayFramebufferScale.x,
                        io.DisplayFramebufferScale.y);

                    ImGui_ImplMetal_NewFrame(m_RenderPassDescriptor);
                    ImGui::NewFrame();

                    // Dockspace is cool but overkill
                    //ImGui::DockSpaceOverViewport(0, ImGui::GetMainViewport(), ImGuiDockNodeFlags_PassthruCentralNode);

                    DisplayOutputFormat outputFormat =
                        m_MetalLayer.pixelFormat == MTLPixelFormatBGR10A2Unorm ? OUTPUT_IS_PQ
                        : m_MetalLayer.pixelFormat == MTLPixelFormatRGBA16Float ? OUTPUT_IS_LINEAR
                        : OUTPUT_IS_SDR;
                    if (m_LastImGuiOutputFormat != static_cast<int>(outputFormat)) {
                        DevUIColors.InitColors(outputFormat);
                        m_LastImGuiOutputFormat = static_cast<int>(outputFormat);
                    }

                    if (showGraphs) {
                        Stats::instance().RenderGraphs();
                    }
                    if (devUIVisible || m_DevUIWasVisible) {
                        DevUISettings::instance().Render();
                        m_DevUIWasVisible = devUIVisible;
                    }

                    ImGui::EndFrame();
                    ImGui::Render();
                    ImDrawData* draw_data = ImGui::GetDrawData();
                    if (draw_data && draw_data->CmdListsCount > 0) {
                        ImGui_ImplMetal_RenderDrawData(draw_data, commandBuffer, renderEncoder);
                    }

                    if (!imguiActive) {
                        // One cleanup frame ran after all ImGui overlays closed (clearing
                        // DevUI keyboard/text-input state and ImGui capture flags). Pause
                        // event queuing while idle so InputEventsQueue cannot grow.
                        ImGuiIO& io = ImGui::GetIO();
                        io.ClearEventsQueue();
                        io.ClearInputKeys();
                        io.SetAppAcceptingEvents(false);
                        m_ImGuiAcceptingEvents = false;
                    }
                }
                m_ImGuiWasActive = imguiActive;
            }
            else if (m_ImGuiAcceptingEvents) {
                // Initial idle frame: suppress ImGui input event queuing while overlays are hidden.
                std::lock_guard<std::mutex> lock(ImGuiPlots::instance().contextMutex());
                if (ImGui::GetCurrentContext()) {
                    ImGuiIO& io = ImGui::GetIO();
                    io.ClearEventsQueue();
                    io.ClearInputKeys();
                    io.SetAppAcceptingEvents(false);
                }
                m_ImGuiAcceptingEvents = false;
            }
        }
#endif

        [renderEncoder endEncoding];
        m_RenderPassDescriptor.colorAttachments[0].texture = nil;
    }}

    bool isRenderPaused() const override { return m_IsPaused.load(); }

    bool hasFrameToPresent() const override
    {
        return m_Drawable && m_CommandBuffer[m_CurrentBuffer];
    }

    virtual void presentFrame(AVFrame* frame, uint64_t targetQpc) override
    { @autoreleasepool {
        if (!hasFrameToPresent()) return;
        auto commandBuffer = m_CommandBuffer[m_CurrentBuffer];
        auto drawable = m_Drawable;

        auto* data = frame->opaque_ref ? reinterpret_cast<MLFrameData*>(frame->opaque_ref->data) : nullptr;
        const int64_t prevPts = data ? data->prevPts : 0;
        const bool isNewFrame = !data || !data->submitted;
        if (data) data->submitted = true;

        // Only capture values and shared callback state. The renderer and
        // AVFrame can both be gone before Metal invokes these handlers.
        auto state = m_PresentState;

        auto recordPresentedFrame = [](const PresentedFrameInfo& pfi) {
        #ifndef IMGUI_DISABLE
            // pass this info for display in the dev UI
            // More stats are set when the frame is presented in addPresentedHandler
            DevUISettings::instance().UpdateMetrics([&](DevUIMetrics& metrics) {
                metrics.presentMode = pfi.presentMode;
                metrics.presentAtTime = pfi.atTime;
                metrics.presentAMDHistory.add(pfi.afterMinimumDuration);
                if (pfi.submittedPresentTime > pfi.vsyncDeadline) {
                    // we missed the current deadline
                    metrics.presentLateMs.add((pfi.submittedPresentTime - pfi.vsyncDeadline) * 1000.0);
                }
                if (pfi.pacingMode == StreamingPreferences::FRAME_PACING_DISPLAY_LOCKED && pfi.late) {
                    // alternate check for lateness
                    metrics.displayLockedMissed++;
                }
                if (pfi.currentEDR > 1.0) {
                    metrics.currentEDR = pfi.currentEDR;
                    metrics.maxPotentialEDR = pfi.maxPotentialEDR;
                    metrics.maxReferenceEDR = pfi.maxReferenceEDR;
                    metrics.referenceWhite = pfi.referenceWhite;
                    metrics.maxNits = pfi.maxNits;
                }
                else {
                    metrics.currentEDR = 1.0;
                }
            });
        #endif
        };

        // track how well we're running within the frame
        CFTimeInterval vsyncTimestamp = m_VsyncTimestamp.load();
        CFTimeInterval vsyncDeadline = m_VsyncDeadline.load();

        auto pfi = PresentedFrameInfo{
            .pacingMode     = FramePacer::instance().GetPacingMode(),
            .atTime         = 0.0,
            .vsyncDeadline  = vsyncDeadline
        };

        pfi.currentEDR = m_CurrentEDR.load();
        pfi.maxPotentialEDR = m_MaxPotentialEDR;
        pfi.maxReferenceEDR = m_MaxReferenceEDR;
        pfi.referenceWhite = m_ReferenceWhite;
        pfi.maxNits = m_MaxNits;

        // prefer the user's choice from DevUI, or use auto-detection
        pfi.presentMode = m_RequestedPresentMode;
        if (pfi.presentMode == StreamingPreferences::PRESENT_AUTO) {
            if (m_SupportsVRR.load()) {
                // display supports VRR
                pfi.presentMode = StreamingPreferences::PRESENT_VRR;
                // VRR should always use Immediate pacing
                pfi.pacingMode = StreamingPreferences::FRAME_PACING_IMMEDIATE;
                FramePacer::instance().SetPacingMode(pfi.pacingMode);
            }
            else if (m_IsVsync.load()) {
                // vsync enabled
                pfi.presentMode = StreamingPreferences::PRESENT_FIXED;
            }
            else {
                // vsync disabled
                pfi.presentMode = StreamingPreferences::PRESENT_NO_VSYNC;
            }
        }

        // If VRR is manually selected, only allow it in fullscreen
        if (pfi.presentMode == StreamingPreferences::PRESENT_VRR && !m_IsFullScreen) {
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                        "VRR presentMode selected but app is not fullscreen, using Fixed");
            pfi.presentMode = StreamingPreferences::PRESENT_FIXED;
        }

        if (pfi.presentMode == StreamingPreferences::PRESENT_VRR) {
            // In VRR mode we schedule based on how long the previous
            // frame should be displayed. The default uses a low value
            // that covers the average GPU time per frame.
            CFTimeInterval duration = 0.0;
            double avgGPUTime = state->averageGPUTime.load();

            // Optionally we can use the host's timestamps to schedule
            // each frame for as long as it was originally displayed. I am
            // not sure this has any actual benefit over using GPU time,
            // but it deserves more testing.
            if (m_UsePTSForVRR) {
                if (prevPts > 0) {
                    int64_t deltaPts = frame->pts - prevPts;
                    if (deltaPts > 0) {
                        double delta = static_cast<double>(deltaPts) / 90000.0;

                        //duration = std::clamp(delta, avgGPUTime, m_MaxRefreshInterval);
                        // we could clamp to the monitor's reported range (m_MaxRefreshInterval),
                        // but  will use Low-Framerate Compensation below this, so let's report accurate values as low as 1fps.

                        duration = std::clamp(delta, avgGPUTime, 1.0);

                        FQLog("[%f] VRR mode pts %.3fs, prevPts %.3fs, delta %.3fs, bounds %.3f/%.3f, present afterMinimumDuration:%.3f ms",
                            CACurrentMediaTime(), frame->pts / 90000.0, prevPts / 90000.0, delta, avgGPUTime * 1000.0, m_MaxRefreshInterval * 1000.0, duration * 1000.0);
                    }
                }
            }
            else {
                // Apple recommends using a min duration using the average GPU time when rendering for VRR.
                duration = std::clamp(avgGPUTime, 0.0, m_MaxRefreshInterval);

                FQLog("[%f] VRR mode %.3fs, bounds %.3f/%.3f, present afterMinimumDuration:%.3f ms",
                    CACurrentMediaTime(), frame->pts / 90000.0, avgGPUTime * 1000.0, m_MaxRefreshInterval * 1000.0, duration * 1000.0);
            }

            pfi.afterMinimumDuration = duration;
        }
        // With fixed V-sync, an untimed present uses the earliest refresh.
        // Keep explicit timing for display-locked playback and the opt-out.
        else if (pfi.presentMode == StreamingPreferences::PRESENT_FIXED &&
                 (pfi.pacingMode == StreamingPreferences::FRAME_PACING_DISPLAY_LOCKED ||
                  !prefersEarliestPresentation())) {
            // Vsync enabled, schedule frames at vsync timestamps. A server that supports
            // clientRefreshRateX100 is needed if the refresh rate is fractional.

            // Target the frame to the end of the next vsync period. This can be achieved if
            // the display is fullscreen and running in Direct mode. In windowed mode or other compositing
            // situations where macOS is in triple-buffering mode, it will be displayed at the end of frame +2
            // |  now   |  +1  |  +2  |
            //          ^      ^      ^
            //         /       |      |
            // deadline  targetTime   worst case composited display time
            CFTimeInterval interval = vsyncDeadline - vsyncTimestamp;
            CFTimeInterval targetTime = vsyncDeadline + interval; // end of frame +1

            if (targetQpc) {
                // targetQpc is the current deadline, so add 1 interval
                targetTime = QpcToMs(targetQpc) / 1000.0;
                targetTime += interval;
            }

            pfi.atTime = targetTime;
            if (pfi.pacingMode == StreamingPreferences::FRAME_PACING_DISPLAY_LOCKED) {
                pfi.late = m_LastAtTime > 0.0 && targetTime - m_LastAtTime > interval * 1.001;
                m_LastAtTime = targetTime;
                pfi.afterMinimumDuration = interval;
            }
        }

        const bool fixedImmediate = pfi.presentMode == StreamingPreferences::PRESENT_FIXED &&
                                    pfi.pacingMode == StreamingPreferences::FRAME_PACING_IMMEDIATE;
        const bool earliest = fixedImmediate && pfi.atTime == 0.0;
        if (m_LastEarliest != static_cast<int>(earliest)) {
            m_LastEarliest = earliest;
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                        "Metal earliest presentation and newest-frame queue: %s (V-sync %s, %d drawables)",
                        earliest ? "on" : "off", m_IsVsync.load() ? "on" : "off", m_MaxFramesInFlight.load());
        }

        const uint64_t nowUs = LiGetMicroseconds();
        const uint64_t beforePresentUs = isNewFrame && data && data->receiveUs && data->receiveUs <= nowUs
                ? nowUs - data->receiveUs : 0;
        pfi.submittedPresentTime = CACurrentMediaTime();

        // The drawable owns its timing sample. No lookup by drawable ID or
        // unbounded list of pending frames if a drawable is never displayed.
        const CFTimeInterval submitted = pfi.submittedPresentTime;
        const int presentMode = pfi.presentMode;
        [drawable addPresentedHandler:^(id<MTLDrawable> d) {
            const CFTimeInterval shown = d.presentedTime;
            if (state->stopping.load()) return;
            if (!std::isfinite(shown) || shown <= submitted) {
                if (fixedImmediate) Stats::instance().SubmitInvalidPresentation(earliest, shown == 0);
                return;
            }

            const double presentDelayMs = (shown - submitted) * 1000.0;
            const auto delayUs = static_cast<uint64_t>(presentDelayMs * 1000.0);
            Stats::instance().SubmitPresentTimeUs(delayUs, presentMode,
                    beforePresentUs ? beforePresentUs + delayUs : 0,
                    fixedImmediate ? (earliest ? FixedTiming::Earliest : FixedTiming::Scheduled) : FixedTiming::Other);
            ImGuiPlots::instance().observeFloat(PLOT_PRESENT_DELAY, static_cast<float>(presentDelayMs));

            double intervalMs = 0;
            if (isNewFrame) {
                const double previous = state->lastPresented.exchange(shown);
                if (previous > 0 && shown > previous) {
                    intervalMs = (shown - previous) * 1000.0;
                    ImGuiPlots::instance().observeFloat(PLOT_FRAMETIME, static_cast<float>(intervalMs));
                }
            }
#ifndef IMGUI_DISABLE
            DevUISettings::instance().UpdateMetrics([&](DevUIMetrics& metrics) {
                metrics.presentDelayMs.add(presentDelayMs);
                if (intervalMs > 0) metrics.presentIntervalMs.add(intervalMs);
            });
#endif
        }];

        // Queue presentation as soon as Metal schedules the buffer.
        [commandBuffer addScheduledHandler:^(id<MTLCommandBuffer>) {
            if (state->stopping.load()) {
                return;
            }

            switch (pfi.presentMode) {
                case StreamingPreferences::PRESENT_VRR:
                    [drawable presentAfterMinimumDuration:pfi.afterMinimumDuration];
                    break;

                case StreamingPreferences::PRESENT_NO_VSYNC:
                    [drawable present];
                    break;

                default:
                case StreamingPreferences::PRESENT_FIXED:
                    if (pfi.afterMinimumDuration > 0.0) {
                        [drawable presentAfterMinimumDuration:pfi.afterMinimumDuration];
                    }
                    else if (pfi.atTime > 0.0) {
                        [drawable presentAtTime:pfi.atTime];
                    }
                    else {
                        [drawable present];
                    }
                    break;
            }

            recordPresentedFrame(pfi);
        }];

        [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> cb) {
            if (state->stopping.load()) {
                return;
            }

            // track GPU time
            const CFTimeInterval GPUTime = cb.GPUEndTime - cb.GPUStartTime;
            if (cb.status != MTLCommandBufferStatusCompleted || cb.GPUStartTime <= 0 ||
                    !std::isfinite(GPUTime) || GPUTime <= 0) return;
            Stats::instance().SubmitGpuTimeUs(static_cast<uint64_t>(GPUTime * 1000000.0));
            const double alpha = 0.25f;
            double avgGPUTime = (GPUTime * alpha) + (state->averageGPUTime.load() * (1.0 - alpha));
            state->averageGPUTime.store(avgGPUTime);
        }];

        [commandBuffer commit];
        [m_CommandBuffer[m_CurrentBuffer] release];
        m_CommandBuffer[m_CurrentBuffer] = nil;

        // we have some time here to flush the cache, this should keep our memory usage low
        CVMetalTextureCacheFlush(m_TextureCache, 0);

        // also check for updated DevUI settings
        applyDevUIConfig();

        // Acquire before selecting another frame. Under load this wait
        // provides backpressure without holding an already dequeued frame.
        nextDrawable(true);
    }}

    // Caller frees frame after we return
    virtual void renderFrame(AVFrame* frame) override
    { @autoreleasepool {
        if (m_IsPaused.load()) {
            // we're paused due to being hidden or off screen,
            // we can just release the drawable and throw away the frame.
            if (m_Drawable) {
                [m_Drawable release];
                m_Drawable = nil;
            }

            return;
        }

        m_CurrentBuffer = (m_CurrentBuffer + 1) % m_MaxFramesInFlight.load();

        // Handle changes to the frame's colorspace from last time we rendered
        if (!updateColorSpaceForFrame(frame)) {
            // Trigger the main thread to recreate the decoder
            SDL_Event event;
            event.type = SDL_RENDER_DEVICE_RESET;
            SDL_PushEvent(&event);
            return;
        }

        // Acquire and validate the drawable before computing video NDC so
        // stale pre-fetched drawables from a prior layer size are discarded.
        id<CAMetalDrawable> drawable = acquireValidatedDrawable();
        if (drawable == nullptr) {
            return;
        }

        // Handle changes to the video size or actual drawable size
        const int drawableWidth = static_cast<int>(drawable.texture.width);
        const int drawableHeight = static_cast<int>(drawable.texture.height);
        if (!updateVideoRegionSizeForFrame(frame, drawableWidth, drawableHeight)) {
            // Trigger the main thread to recreate the decoder
            SDL_Event event;
            event.type = SDL_RENDER_DEVICE_RESET;
            SDL_PushEvent(&event);
            return;
        }

        renderFrameIntoDrawable(frame, drawable);
    }}

    id<MTLDevice> getMetalDevice() {
        StreamingPreferences *prefs = StreamingPreferences::get();
        if (prefs->rendererSelection == StreamingPreferences::RS_AVSBDL || qgetenv("VT_FORCE_METAL") == "0") {
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                        "Avoiding Metal renderer due to VT_FORCE_METAL=0 override.");
            return nullptr;
        }

        NSArray<id<MTLDevice>> *devices = [MTLCopyAllDevices() autorelease];
        if (devices.count == 0) {
            SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                         "No Metal device found!");
            return nullptr;
        }

        // First, try to find a low power (Intel) or unified memory (Apple Silicon) GPU
        for (id<MTLDevice> device in devices) {
            // choose iGPU on Intel Macs
            if (device.isLowPower || device.hasUnifiedMemory) {
                return device;
            }
        }

        // Next, we'll just try to pick something internal to the system
        for (id<MTLDevice> device in devices) {
            if (!device.isRemovable) {
                return device;
            }
        }

        // Use the system-default device
        return [MTLCreateSystemDefaultDevice() autorelease];
    }

    virtual bool initialize(PDECODER_PARAMETERS params) override
    { @autoreleasepool {
        int err;
        m_Window = params->window;
        id<MTLDevice> device = getMetalDevice();
        if (!device) {
            m_InitFailureReason = InitFailureReason::NoSoftwareSupport;
            return false;
        }

        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Selected Metal device: %s",
                    device.name.UTF8String);

        if (m_HwAccel && !checkDecoderCapabilities(device, params)) {
            return false;
        }

        err = av_hwdevice_ctx_create(&m_HwContext,
                                     AV_HWDEVICE_TYPE_VIDEOTOOLBOX,
                                     nullptr,
                                     nullptr,
                                     0);
        if (err < 0) {
            SDL_LogWarn(SDL_LOG_CATEGORY_APPLICATION,
                        "av_hwdevice_ctx_create() failed for VT decoder: %d",
                        err);
            m_InitFailureReason = InitFailureReason::NoSoftwareSupport;
            return false;
        }

        // Create the Metal texture cache for our CVPixelBuffers
        NSDictionary *textureAttributes = @{
            // NB: kCVMetalTextureUsage is documented as if it's a key used in the
            // cacheAttributes dictionary, but it is actually for textureAttributes
            // (as confirmed by Metal Validation failures for incorrect usages).
            (__bridge NSString *)kCVMetalTextureUsage: @(MTLTextureUsageShaderRead)
        };

        err = CVMetalTextureCacheCreate(kCFAllocatorDefault,
                                        nullptr,
                                        device,
                                        (__bridge CFDictionaryRef)textureAttributes,
                                        &m_TextureCache);

        if (err != kCVReturnSuccess) {
            SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                         "CVMetalTextureCacheCreate() failed: %d",
                         err);
            return false;
        }

        // Compile our shaders
        NSError* error = nil;
        QString shaderSource = QString::fromUtf8(Path::readDataFile("vt_renderer.metal"));
        m_ShaderLibrary = [device newLibraryWithSource:shaderSource.toNSString() options:nullptr error:&error];
        if (!m_ShaderLibrary) {
            SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                         "Failed to compile shaders: %s", error.localizedDescription.UTF8String);
            return false;
        }

        // Create a command queue for submission
        m_CommandQueue = [device newCommandQueue];

        // we'll reuse one renderPassDescriptor by changing its texture
        m_RenderPassDescriptor = [[MTLRenderPassDescriptor alloc] init];
        m_RenderPassDescriptor.colorAttachments[0].loadAction = MTLLoadActionClear;
        m_RenderPassDescriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        m_RenderPassDescriptor.colorAttachments[0].storeAction = MTLStoreActionStore;

        // Add the Metal view to the window if we're not in test-only mode
        //
        // NB: Test-only renderers may be created on a non-main thread, so
        // we don't want to touch the view hierarchy in that context.
        if (!params->testOnly) {
            m_MetalView = SDL_Metal_CreateView(m_Window);
            if (!m_MetalView) {
                SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                             "SDL_Metal_CreateView() failed: %s",
                             SDL_GetError());
                return false;
            }

            m_MetalLayer = (CAMetalLayer*)SDL_Metal_GetLayer(m_MetalView);

            // Choose a device
            m_MetalLayer.device = device;
            m_MetalLayer.maximumDrawableCount = std::clamp(m_MaxFramesInFlight.load(), 2, 3);
            m_MetalLayer.allowsNextDrawableTimeout = YES;
            m_MetalLayer.opaque = YES;

            // Allow EDR content if we're streaming in a 10-bit format
            m_MetalLayer.wantsExtendedDynamicRangeContent = !!(params->videoFormat & VIDEO_FORMAT_MASK_10BIT);

            // check fullscreen state, VRR, and refresh rate
            refreshWindowMetadata();

            // I would completely remove the ability to run this renderer without vsync
            // but someone may want it for something.
            m_MetalLayer.displaySyncEnabled = YES;
            m_IsVsync.store(true);
            if (m_IsFullScreen) {
                if (!params->enableVsync) {
                    // Allow v-sync disabled only in fullscreen
                    m_MetalLayer.displaySyncEnabled = NO;
                    m_IsVsync.store(false);
                    SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                                "V-sync disabled per request in fullscreen");
                }
            }
            else {
                SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                            "V-sync enforced when running in a window");
            }
        }

        // This doesn't seem to produce any benefit...
        // m_Activity = [[NSProcessInfo processInfo] beginActivityWithOptions:NSActivityUserInitiated | NSActivityLatencyCritical
        //                                                                reason:@"Moonlight low-latency"];
        // [m_Activity retain];
        // SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Begin macOS latency-critical activity.");

        return true;
    }}

    virtual void notifyOverlayUpdated(Overlay::OverlayType type) override
    { @autoreleasepool {
        SDL_Surface* newSurface = Session::get()->getOverlayManager().getUpdatedOverlaySurface(type);
        bool overlayEnabled = Session::get()->getOverlayManager().isOverlayEnabled(type);
        if (newSurface == nullptr && overlayEnabled) {
            // The overlay is enabled and there is no new surface. Leave the old texture alone.
            return;
        }

        SDL_AtomicLock(&m_OverlayLock);
        auto oldTexture = m_OverlayTextures[type];
        m_OverlayTextures[type] = nullptr;
        SDL_AtomicUnlock(&m_OverlayLock);
        [oldTexture release];

        // If the overlay is disabled, we're done
        if (!overlayEnabled) {
            SDL_FreeSurface(newSurface);
            return;
        }

        // Create a texture to hold our pixel data
        SDL_assert(!SDL_MUSTLOCK(newSurface));
        SDL_assert(newSurface->format->format == SDL_PIXELFORMAT_ARGB8888);
        auto texDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                          width:newSurface->w
                                                                         height:newSurface->h
                                                                      mipmapped:NO];
        texDesc.cpuCacheMode = MTLCPUCacheModeWriteCombined;
        texDesc.storageMode = m_MetalLayer.device.hasUnifiedMemory ? MTLStorageModeShared : MTLStorageModeManaged;
        texDesc.usage = MTLTextureUsageShaderRead;
        auto newTexture = [m_MetalLayer.device newTextureWithDescriptor:texDesc];

        // Load the pixel data into the new texture
        [newTexture replaceRegion:MTLRegionMake2D(0, 0, newSurface->w, newSurface->h)
                      mipmapLevel:0
                        withBytes:newSurface->pixels
                      bytesPerRow:newSurface->pitch];

        // The surface is no longer required
        SDL_FreeSurface(newSurface);
        newSurface = nullptr;

        SDL_AtomicLock(&m_OverlayLock);
        m_OverlayTextures[type] = newTexture;
        SDL_AtomicUnlock(&m_OverlayLock);
    }}

    virtual void notifyVsyncTimestamps(double timestamp, double deadline) override
    {
        m_VsyncTimestamp.store(timestamp);
        m_VsyncDeadline.store(deadline);
    }

    virtual bool prepareDecoderContext(AVCodecContext* context, AVDictionary**) override
    {
        if (m_HwAccel) {
            context->hw_device_ctx = av_buffer_ref(m_HwContext);
        }

        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Using Metal renderer with %s decoding",
                    m_HwAccel ? "hardware" : "software");

        return true;
    }

    int getDecoderColorspace() override
    {
        // macOS seems to handle Rec 601 best
        return COLORSPACE_REC_601;
    }

    int getDecoderCapabilities() override
    {
        return CAPABILITY_REFERENCE_FRAME_INVALIDATION_HEVC |
               CAPABILITY_REFERENCE_FRAME_INVALIDATION_AV1;
    }

    int getRendererAttributes() override
    {
        return RENDERER_ATTRIBUTE_HDR_SUPPORT;
    }

    bool isPixelFormatSupported(int videoFormat, AVPixelFormat pixelFormat) override
    {
        if (m_HwAccel) {
            return pixelFormat == AV_PIX_FMT_VIDEOTOOLBOX;
        }
        else {
            if (pixelFormat == AV_PIX_FMT_VIDEOTOOLBOX) {
                // VideoToolbox frames are always supported
                return true;
            }
            else {
                // Otherwise it's supported if we can map it
                const int expectedPixelDepth = (videoFormat & VIDEO_FORMAT_MASK_10BIT) ? 10 : 8;
                const int expectedLog2ChromaW = (videoFormat & VIDEO_FORMAT_MASK_YUV444) ? 0 : 1;
                const int expectedLog2ChromaH = (videoFormat & VIDEO_FORMAT_MASK_YUV444) ? 0 : 1;

                const AVPixFmtDescriptor* formatDesc = av_pix_fmt_desc_get(pixelFormat);
                if (!formatDesc) {
                    // This shouldn't be possible but handle it anyway
                    SDL_assert(formatDesc);
                    return false;
                }

                int planes = av_pix_fmt_count_planes(pixelFormat);
                return (planes == 2 || planes == 3) &&
                       formatDesc->comp[0].depth == expectedPixelDepth &&
                       formatDesc->log2_chroma_w == expectedLog2ChromaW &&
                       formatDesc->log2_chroma_h == expectedLog2ChromaH;
            }
        }
    }

    void refreshWindowMetadata()
    {
        if (![NSThread isMainThread]) {
            m_MainThreadCall.run([this] { refreshWindowMetadata(); });
            return;
        }
        // Get the current window from SDL if it wasn't passed in
        NSWindow* nswindow = getNSWindow();
        if (nswindow) {
            NSScreen* screen = [nswindow screen];
            if (!screen) {
                SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                            "Output display: not found");
                return;
            }

            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Display change: %s", [screen.localizedName UTF8String]);
            NSDictionary *deviceDescription = screen.deviceDescription;
            [deviceDescription enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
                NSString *keyString = [key description];
                NSString *valueString = [value description];
                SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "%s: %s",
                            keyString.UTF8String, valueString.UTF8String);
            }];

            // SDL's display change detection will call notifyWindowChanged() but there are some Apple-specific
            // notifications we need to watch out for, such as moving off screen or into the background.
            // We still have to decode everything anyway, but DisplayLink changes framerates when the window is not
            // visible, and it's better to pause in that situation.
            if (m_Observer != nil) {
                [m_Observer stop];
                [m_Observer release];
                m_Observer = nil;
            }
            m_Observer = [[VTMetalObserver alloc] initWithRenderer:this forWindow:nswindow];

            m_MinRefreshInterval = screen.minimumRefreshInterval; // highest Hz
            m_MaxRefreshInterval = screen.maximumRefreshInterval; // lowest Hz

            bool isVRR = m_MinRefreshInterval != m_MaxRefreshInterval;
            m_IsFullScreen = ((nswindow.styleMask & NSWindowStyleMaskFullScreen) == NSWindowStyleMaskFullScreen);
            bool isProMotion = isVRR && screen.displayUpdateGranularity > 0.0;
            if (isProMotion) {
                if (m_ProMotionAllowsVRR) {
                    SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                                "ProMotion display detected, but allowing VRR from %.0f-%.0f Hz",
                                1.0f / m_MaxRefreshInterval, 1.0f / m_MinRefreshInterval);
                    isVRR = true;
                }
                else {
                    // ProMotion displays like MacBook Pro are detected as VRR but behave
                    // badly since they can only operate at 120hz, 60hz, and a few lower rates.
                    // This should also handle the low power use case where it will run at 60hz.
                    if (m_IsFullScreen) {
                        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                                    "ProMotion display detected (displayUpdateGranularity %.3fms), treating as a fixed %.2f Hz display",
                                    screen.displayUpdateGranularity * 1000.0, 1.0f / m_MinRefreshInterval);
                        isVRR = false;
                    }
                }
            }

            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Min/max refresh interval: %.2f/%.2f ms",
                        m_MinRefreshInterval * 1000.0, m_MaxRefreshInterval * 1000.0);
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Display update granularity: %.2f ms",
                        screen.displayUpdateGranularity * 1000.0);
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Supports VRR: %s",
                        isVRR ? "yes" : (isProMotion ? "no, display is ProMotion" : "no, only one refresh interval"));
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Is fullscreen: %s",
                        m_IsFullScreen ? "yes" : "no");

            m_SupportsVRR.store(false);

            if (isVRR) {
                if (m_IsFullScreen) {
                    m_SupportsVRR.store(true);
                    SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                        "Output display: %s / VRR supported, refresh range %.2f-%.2f Hz",
                        [screen.localizedName UTF8String],
                        1.0f / m_MaxRefreshInterval, 1.0f / m_MinRefreshInterval);
                }
                else {
                    SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                        "Output display: %s @ %.2f Hz / VRR supported but inactive (not fullscreen)",
                        [screen.localizedName UTF8String], 1.0f / m_MinRefreshInterval);
                }
            }
            else {
                SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Output display: %s @ %.2f Hz fixed",
                    [screen.localizedName UTF8String], 1.0f / m_MinRefreshInterval);
            }

            setCurrentEDR(screen);
            updateMetalLayerDrawableSize(true);

        #ifndef IMGUI_DISABLE
            DevUISettings::instance().SetConfig([=](DevUIConfig& config) {
                config.isVRR = isVRR;
                config.isFullscreen = m_IsFullScreen;
                config.isProMotion = isProMotion;
            });
        #endif
        }
    }

    static void queryDisplayModes(CGDirectDisplayID displayId,
                                  int& outScreenBackingWidth,
                                  int& outScreenBackingHeight,
                                  int& outNativePixelWidth,
                                  int& outNativePixelHeight)
    {
        outScreenBackingWidth = 0;
        outScreenBackingHeight = 0;
        outNativePixelWidth = 0;
        outNativePixelHeight = 0;

        if (CGDisplayModeRef curMode = CGDisplayCopyDisplayMode(displayId)) {
            outScreenBackingWidth = static_cast<int>(CGDisplayModeGetPixelWidth(curMode));
            outScreenBackingHeight = static_cast<int>(CGDisplayModeGetPixelHeight(curMode));
            CGDisplayModeRelease(curMode);
        }

        // Mirrored sets can report another display's native mode; keep default backing size.
        if (CGDisplayIsInMirrorSet(displayId)) {
            return;
        }

        NSDictionary* opts = @{
            (__bridge NSString*)kCGDisplayShowDuplicateLowResolutionModes: @YES
        };
        CFArrayRef modeList = CGDisplayCopyAllDisplayModes(displayId, (__bridge CFDictionaryRef)opts);
        if (!modeList) {
            return;
        }

        uint64_t bestNativePixels = 0;
        const CFIndex count = CFArrayGetCount(modeList);
        for (CFIndex i = 0; i < count; i++) {
            auto mode = static_cast<CGDisplayModeRef>(const_cast<void*>(CFArrayGetValueAtIndex(modeList, i)));
            if ((CGDisplayModeGetIOFlags(mode) & kDisplayModeNativeFlag) != 0) {
                const uint64_t pw = static_cast<uint64_t>(CGDisplayModeGetPixelWidth(mode));
                const uint64_t ph = static_cast<uint64_t>(CGDisplayModeGetPixelHeight(mode));
                if (pw * ph > bestNativePixels) {
                    bestNativePixels = pw * ph;
                    outNativePixelWidth = static_cast<int>(pw);
                    outNativePixelHeight = static_cast<int>(ph);
                }
            }
        }
        CFRelease(modeList);
    }

    void updateMetalLayerDrawableSize(bool forceRefreshDisplayMode)
    {
        if (![NSThread isMainThread] || !m_MetalLayer || !m_Window) {
            return;
        }

        VtMetalSizing::MetalLayerSizingInput input;
        input.allowScaledFullscreenCap = m_EnableNativeFullscreenScale;

        int sdlWinW = 0, sdlWinH = 0;
        SDL_GetWindowSize(m_Window, &sdlWinW, &sdlWinH);
        int sdlBackingW = 0, sdlBackingH = 0;
        SDL_Metal_GetDrawableSize(m_Window, &sdlBackingW, &sdlBackingH);

        const CGSize layerBounds = m_MetalLayer.bounds.size;
        input.windowLogicalWidth = layerBounds.width > 0.0 ? static_cast<int>(std::lround(layerBounds.width)) : sdlWinW;
        input.windowLogicalHeight = layerBounds.height > 0.0 ? static_cast<int>(std::lround(layerBounds.height)) : sdlWinH;
        input.backingWidth = sdlBackingW;
        input.backingHeight = sdlBackingH;

        NSWindow* nswindow = getNSWindow();
        NSScreen* screen = nswindow ? [nswindow screen] : nil;
        const Uint32 windowFlags = SDL_GetWindowFlags(m_Window);
        const bool sdlFullscreen = (windowFlags & SDL_WINDOW_FULLSCREEN) != 0;

        if (nswindow) {
            input.backingScaleFactor = static_cast<double>(nswindow.backingScaleFactor);
            if (layerBounds.width > 0.0 && layerBounds.height > 0.0 &&
                input.backingScaleFactor > 0.0 && (windowFlags & SDL_WINDOW_ALLOW_HIGHDPI)) {
                input.backingWidth = static_cast<int>(std::lround(layerBounds.width * input.backingScaleFactor));
                input.backingHeight = static_cast<int>(std::lround(layerBounds.height * input.backingScaleFactor));
            }
            const bool cocoaFullscreen = (nswindow.styleMask & NSWindowStyleMaskFullScreen) == NSWindowStyleMaskFullScreen;
            input.isFullscreen = cocoaFullscreen || sdlFullscreen;
        }
        else {
            input.isFullscreen = sdlFullscreen;
            if (input.windowLogicalWidth > 0 && input.backingWidth > 0) {
                input.backingScaleFactor = static_cast<double>(input.backingWidth) / static_cast<double>(input.windowLogicalWidth);
            }
        }

        if (screen) {
            if (input.backingScaleFactor <= 0.0) {
                input.backingScaleFactor = static_cast<double>(screen.backingScaleFactor);
            }
            input.screenLogicalWidth = static_cast<int>(std::lround(screen.frame.size.width));
            input.screenLogicalHeight = static_cast<int>(std::lround(screen.frame.size.height));

            // Only enumerate CG display modes when we may actually cap a scaled HiDPI fullscreen layer.
            if (input.allowScaledFullscreenCap && input.isFullscreen && input.backingScaleFactor > 1.01) {
                NSNumber* screenNumber = screen.deviceDescription[@"NSScreenNumber"];
                if (screenNumber) {
                    const CGDirectDisplayID displayId = static_cast<CGDirectDisplayID>([screenNumber unsignedIntValue]);
                    if (forceRefreshDisplayMode || displayId != m_CachedDisplayId ||
                        m_CachedNativePixelWidth <= 0 || m_CachedNativePixelHeight <= 0) {
                        queryDisplayModes(displayId,
                                          m_CachedScreenBackingWidth, m_CachedScreenBackingHeight,
                                          m_CachedNativePixelWidth, m_CachedNativePixelHeight);
                        m_CachedDisplayId = displayId;
                    }
                    input.screenBackingWidth = m_CachedScreenBackingWidth;
                    input.screenBackingHeight = m_CachedScreenBackingHeight;
                    input.nativePixelWidth = m_CachedNativePixelWidth;
                    input.nativePixelHeight = m_CachedNativePixelHeight;
                }
            }

            if (input.screenBackingWidth <= 0 || input.screenBackingHeight <= 0) {
                input.screenBackingWidth = static_cast<int>(std::lround(screen.frame.size.width * screen.backingScaleFactor));
                input.screenBackingHeight = static_cast<int>(std::lround(screen.frame.size.height * screen.backingScaleFactor));
            }
        }

        const auto decision = VtMetalSizing::computeTargetMetalLayerSize(input);
        if (decision.targetDrawableWidth <= 0 || decision.targetDrawableHeight <= 0) {
            return;
        }

        const CGSize currentLayerSize = m_MetalLayer.drawableSize;
        const double currentScale = static_cast<double>(m_MetalLayer.contentsScale);
        const bool layerSizeDiffers =
            std::lround(currentLayerSize.width) != decision.targetDrawableWidth ||
            std::lround(currentLayerSize.height) != decision.targetDrawableHeight;
        const bool layerScaleDiffers = std::fabs(currentScale - decision.targetContentsScale) > 0.001;

        const bool targetChanged =
            m_TargetDrawableWidth.load(std::memory_order_relaxed) != decision.targetDrawableWidth ||
            m_TargetDrawableHeight.load(std::memory_order_relaxed) != decision.targetDrawableHeight;

        m_BackingWidth.store(input.backingWidth, std::memory_order_relaxed);
        m_BackingHeight.store(input.backingHeight, std::memory_order_relaxed);
        m_TargetDrawableWidth.store(decision.targetDrawableWidth, std::memory_order_relaxed);
        m_TargetDrawableHeight.store(decision.targetDrawableHeight, std::memory_order_relaxed);
        m_LayerReducedActive.store(decision.reducedFromBacking, std::memory_order_relaxed);

        // Touch the CAMetalLayer only when reducing or restoring from a reduced state, or when out of sync.
        if (decision.reducedFromBacking || m_LayerReducedFromBacking) {
            if (layerSizeDiffers || layerScaleDiffers) {
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                m_MetalLayer.contentsScale = static_cast<CGFloat>(decision.targetContentsScale);
                m_MetalLayer.drawableSize = CGSizeMake(decision.targetDrawableWidth, decision.targetDrawableHeight);
                [CATransaction commit];
            }
        }
        m_LayerReducedFromBacking = decision.reducedFromBacking;

        // A persistent SDL/WindowServer mismatch must not restart our retry
        // budget every time the render thread requests a resync.
        if (targetChanged) {
            m_LayerSizeGeneration.fetch_add(1, std::memory_order_release);
        }

        if (decision.targetDrawableWidth != m_LastLoggedTargetWidth ||
            decision.targetDrawableHeight != m_LastLoggedTargetHeight ||
            decision.reducedFromBacking != m_LastLoggedReduced) {
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                        "Metal layer drawable size: %dx%d (backing %dx%d, logical %dx%d, native %dx%d, scale %.3f, reduced=%d, fullscreen=%d)",
                        decision.targetDrawableWidth, decision.targetDrawableHeight,
                        input.backingWidth, input.backingHeight,
                        input.windowLogicalWidth, input.windowLogicalHeight,
                        input.nativePixelWidth, input.nativePixelHeight,
                        decision.targetContentsScale,
                        decision.reducedFromBacking ? 1 : 0,
                        input.isFullscreen ? 1 : 0);
            m_LastLoggedTargetWidth = decision.targetDrawableWidth;
            m_LastLoggedTargetHeight = decision.targetDrawableHeight;
            m_LastLoggedReduced = decision.reducedFromBacking;
        }
    }

    void scheduleLayerSizeSyncOnMainThread()
    {
        if (!m_LayerSyncState || m_LayerSyncState->syncPending.exchange(true, std::memory_order_acq_rel)) {
            return;
        }
        auto syncState = m_LayerSyncState;
        VTMetalRenderer* selfPtr = this;
        dispatch_async(dispatch_get_main_queue(), ^{
            std::lock_guard<std::mutex> lock(syncState->mutex);
            syncState->syncPending.store(false, std::memory_order_release);
            if (!syncState->stopped) {
                selfPtr->updateMetalLayerDrawableSize(false);
            }
        });
    }

    id<CAMetalDrawable> acquireValidatedDrawable()
    {
        const uint64_t layerGen = m_LayerSizeGeneration.load(std::memory_order_acquire);
        const int targetW = m_TargetDrawableWidth.load(std::memory_order_relaxed);
        const int targetH = m_TargetDrawableHeight.load(std::memory_order_relaxed);
        const int cachedW = m_Drawable ? static_cast<int>(m_Drawable.texture.width) : 0;
        const int cachedH = m_Drawable ? static_cast<int>(m_Drawable.texture.height) : 0;

        id<CAMetalDrawable> drawable = nil;
        const bool changed = layerGen != m_SeenLayerSizeGeneration;
        if (changed) m_LayerDriftSyncAttempts = 0;
        if (m_LayerDriftSyncAttempts < 3 && VtMetalSizing::shouldRefreshCachedDrawable(
                layerGen, m_SeenLayerSizeGeneration, cachedW, cachedH, targetW, targetH)) {
            m_SeenLayerSizeGeneration = layerGen;
            drawable = nextDrawable(true);
        }
        else {
            drawable = nextDrawable(false);
        }

        if (!drawable) {
            return nil;
        }

        const int actualW = static_cast<int>(drawable.texture.width);
        const int actualH = static_cast<int>(drawable.texture.height);
        if (targetW > 0 && targetH > 0) {
            if (actualW == targetW && actualH == targetH) {
                m_LayerDriftSyncAttempts = 0;
            }
            else if (m_LayerDriftSyncAttempts < 3) {
                // SDL/AppKit updated CAMetalLayer asynchronously; re-sync on main without blocking.
                m_LayerDriftSyncAttempts++;
                scheduleLayerSizeSyncOnMainThread();
            }
        }

        return drawable;
    }

    bool notifyWindowChanged(PWINDOW_STATE_CHANGE_INFO info) override
    {
        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Metal renderer is handling window change: %dx%d on display %d",
                    info->width, info->height, info->displayIndex);

        refreshWindowMetadata();

        auto unhandledStateFlags = info->stateChangeFlags;

        // We can always handle size changes
        unhandledStateFlags &= ~WINDOW_STATE_CHANGE_SIZE;

        // We can handle monitor changes
        unhandledStateFlags &= ~WINDOW_STATE_CHANGE_DISPLAY;

        // If nothing is left, we handled everything
        return unhandledStateFlags == 0;
    }

    NSWindow* getNSWindow()
    {
        NSWindow *nswindow = nil;
        SDL_SysWMinfo info;
        SDL_VERSION(&info.version);
        if (SDL_GetWindowWMInfo(m_Window, &info) && info.subsystem == SDL_SYSWM_COCOA) {
            nswindow = (__bridge NSWindow *)info.info.cocoa.window;
        }
        return nswindow;
    }

    void setPaused(bool isPaused)
    {
        m_IsPaused.store(isPaused);
        m_PresentState->lastPresented.store(0.0);
        Stats::instance().SetPaused(isPaused);

        if (isPaused) {
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Metal renderer paused, window not visible");
        }
        else {
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Metal renderer resumed");
        }
    }

    void setCurrentEDR(NSScreen* screen)
    {
        m_MaxPotentialEDR = screen.maximumPotentialExtendedDynamicRangeColorComponentValue;
        m_MaxReferenceEDR = screen.maximumReferenceExtendedDynamicRangeColorComponentValue;
        m_ReferenceWhite  = m_MaxReferenceEDR > 1.0 ? 100.0f : 203.0f; // SDR is 100 nits in MBP's HDR Video preset (reference mode)

        float currentEDR = screen.maximumExtendedDynamicRangeColorComponentValue;
        if (currentEDR != m_CurrentEDR.load()) {
            m_CurrentEDR.store(currentEDR);
        }

        DevUISettings::instance().SetConfig([=](DevUIConfig& config) {
            config.isReferenceModeDisplay = m_MaxReferenceEDR > 1.0;
            config.referenceWhite = m_ReferenceWhite;
        });
    }

    void startGPUCapture()
    {
        if (m_IsGPUCapturing) return;

        MTLCaptureManager *captureMgr = [MTLCaptureManager sharedCaptureManager];

        // capture all work from our command queue, but ignore ImGui
        MTLCaptureDescriptor *captureDesc = [[MTLCaptureDescriptor new] autorelease];
		captureDesc.captureObject = m_CommandQueue;

        const char* filePath = "/tmp/moonlight.gputrace";
		if (strlen(filePath)) {
			if ([captureMgr respondsToSelector: @selector(supportsDestination:)] &&
				[captureMgr supportsDestination: MTLCaptureDestinationGPUTraceDocument] ) {

				NSString* expandedFilePath = [[NSString stringWithUTF8String: filePath] stringByExpandingTildeInPath];
				SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Capturing GPU trace to file %s.", expandedFilePath.UTF8String);

				captureDesc.destination = MTLCaptureDestinationGPUTraceDocument;
				captureDesc.outputURL = [NSURL fileURLWithPath: expandedFilePath];

                NSError* error = nil;
                if (![captureMgr startCaptureWithDescriptor:captureDesc error:&error]) {
                    SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                                 "Failed to start GPU capture: %s", error.localizedDescription.UTF8String);
                    return;
                }

                m_IsGPUCapturing = true;
			}
        }
    }

    void stopGPUCapture()
    {
        if (m_IsGPUCapturing) {
		    [[MTLCaptureManager sharedCaptureManager] stopCapture];
		    m_IsGPUCapturing = false;
        }
	}

    id<CAMetalDrawable> nextDrawable(bool forceNew=false)
    {
        if (forceNew) {
            // release the cached drawable so a new one will be requested
            if (m_Drawable) {
                [m_Drawable release];
                m_Drawable = nil;
            }
        }

        if (m_Drawable == nil) {
            id<CAMetalDrawable> drawable = [m_MetalLayer nextDrawable];
            if (!drawable) {
                return nil;
            }

            m_Drawable = [drawable retain];
        }

        return m_Drawable;
    }

    id<MTLCommandBuffer> getCommandBuffer()
    {
        if (!m_CommandBuffer[m_CurrentBuffer]) {
            m_CommandBuffer[m_CurrentBuffer] = [[m_CommandQueue commandBuffer] retain];
            m_CommandBuffer[m_CurrentBuffer].label = @"vt_metal command buffer";
        }
        return m_CommandBuffer[m_CurrentBuffer];
    }

    void applyDevUIConfig()
    {
    #ifndef IMGUI_DISABLE
        // we may need to apply changes from DevUI, but only check once per second
        uint64_t now = QpcNow();
        if (m_LastDevUI > 0 && QpcToMs(now - m_LastDevUI) < 1000.0) {
            return;
        }
        m_LastDevUI = now;

        auto cfg = DevUISettings::instance().GetConfig();
        if (m_MaxFramesInFlight.load() != cfg.maxFramesInFlight) {
            m_MainThreadCall.run([this, cfg] {
                SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Applied change of maxFramesInFlight to %d", cfg.maxFramesInFlight);
                m_MaxFramesInFlight.store(cfg.maxFramesInFlight);
                m_MetalLayer.maximumDrawableCount = std::clamp(cfg.maxFramesInFlight, 2, 3);
            });
        }

        if (m_ProMotionAllowsVRR != cfg.proMotionAllowsVRR) {
            m_ProMotionAllowsVRR = cfg.proMotionAllowsVRR;
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Applied change of proMotionAllowsVRR to %d", m_ProMotionAllowsVRR);
            refreshWindowMetadata();
        }

        if (m_UsePTSForVRR != cfg.usePTSForVRR) {
            m_UsePTSForVRR = cfg.usePTSForVRR;
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Applied change of usePTSForVRR to %d", m_UsePTSForVRR);
        }

        if (m_RequestedPresentMode != cfg.presentMode) {
            m_RequestedPresentMode = cfg.presentMode;
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Applied change of presentMode to %d", m_RequestedPresentMode);

            // change vsync if necessary
            bool vsyncEnabled = YES;
            if (m_RequestedPresentMode == StreamingPreferences::PRESENT_NO_VSYNC) {
                vsyncEnabled = NO;
            }
            if (m_MetalLayer.displaySyncEnabled != vsyncEnabled) {
                m_MainThreadCall.run([this, vsyncEnabled] {
                    SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Applied change of vsync to %d", vsyncEnabled);
                    m_MetalLayer.displaySyncEnabled = vsyncEnabled;
                    m_IsVsync.store(vsyncEnabled);
                });
            }
        }

        if (m_UseEDR != cfg.useEDR) {
            m_UseEDR = cfg.useEDR;
            m_HdrMetadataChanged = true;

            // toggling EDR changes the pixelFormat, meaning we need to throw away
            // the previously fetched drawable. If we don't do this, there will be 1 frame of glitched output.
            m_NeedNewDrawable = true;
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Applied change of useEDR to %d", m_UseEDR);
        }

        if (m_ReferenceWhite != cfg.referenceWhite) {
            m_ReferenceWhite = cfg.referenceWhite;
            m_HdrMetadataChanged = true;
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Applied change of ReferenceWhite to %.2f", m_ReferenceWhite);
        }

        if (m_MinNits != cfg.minNits) {
            m_MinNits = cfg.minNits;
            m_HdrMetadataChanged = true;
            m_OverrideNits = true;
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Applied change of MinNits to %.4f", m_MinNits);
        }

        if (m_MaxNits != cfg.maxNits) {
            m_MaxNits = cfg.maxNits;
            m_HdrMetadataChanged = true;
            m_OverrideNits = true;
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Applied change of MaxNits to %.2f", m_MaxNits);
        }

        if (const char* env_capture = std::getenv("MTL_CAPTURE_ENABLED");
            env_capture && std::strcmp(env_capture, "1") == 0)
        {
            static bool captureGPUTrace = cfg.captureGPUTrace;
            if (captureGPUTrace != cfg.captureGPUTrace) {
                captureGPUTrace = cfg.captureGPUTrace;
                if (!m_IsGPUCapturing) {
                    startGPUCapture();
                }
                else {
                    stopGPUCapture();
                }
            }
        }

        m_EarliestPresent = cfg.earliestPresent;
        if (m_ShowMetalHUD != cfg.showMetalHud) {
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Applied change of showMetalHud to %d", cfg.showMetalHud);
            m_ShowMetalHUD = cfg.showMetalHud;

            showMetalHud(m_ShowMetalHUD);
        }
    #endif
    }

private:
    bool m_HwAccel;
    SDL_Window* m_Window;
    AVBufferRef* m_HwContext;
    CAMetalLayer* m_MetalLayer;
    CVMetalTextureCacheRef m_TextureCache;
    CVMetalTextureRef m_CVMetalTextures[MAX_FRAMES_IN_FLIGHT][MAX_VIDEO_PLANES];
    id<NSObject> m_Activity;
    id<MTLBuffer> m_CscParamsBuffer;
    id<MTLBuffer> m_VideoVertexBuffer;
    id<MTLTexture> m_OverlayTextures[Overlay::OverlayMax];
    SDL_SpinLock m_OverlayLock;
    MTLRenderPassDescriptor* m_RenderPassDescriptor;
    id<MTLRenderPipelineState> m_VideoPipelineState;
    id<MTLRenderPipelineState> m_OverlayPipelineState;
    id<MTLLibrary> m_ShaderLibrary;
    id<MTLCommandQueue> m_CommandQueue;
    id<MTLCommandBuffer> m_CommandBuffer[MAX_FRAMES_IN_FLIGHT];
    uint32_t m_CurrentBuffer;
    id<MTLTexture> m_SwMappingTextures[MAX_FRAMES_IN_FLIGHT][MAX_VIDEO_PLANES];
    SDL_MetalView m_MetalView;
    int m_LastFrameWidth;
    int m_LastFrameHeight;
    int m_LastDrawableWidth;
    int m_LastDrawableHeight;

    std::shared_ptr<PresentCallbackState> m_PresentState;
    std::atomic<int> m_MaxFramesInFlight;
    bool m_IsFullScreen;
    bool m_ProMotionAllowsVRR;
    bool m_UsePTSForVRR;
    bool m_UseEDR;
    bool m_NeedNewDrawable;
    bool m_ShowMetalHUD;
    float m_MaxPotentialEDR;
    std::atomic<float> m_CurrentEDR;
    float m_MaxReferenceEDR;
    float m_ReferenceWhite;
    int m_RequestedPresentMode;
    CFTimeInterval m_MinRefreshInterval;
    CFTimeInterval m_MaxRefreshInterval;
    std::atomic<bool> m_SupportsVRR;
    std::atomic<bool> m_IsPaused;
    bool m_EarliestPresent = StreamingPreferences::get()->metalEarliestPresent;
    uint64_t m_LastDevUI = 0;
    int m_LastEarliest = -1;
    CFTimeInterval m_LastAtTime = 0;
    std::atomic<bool> m_IsVsync;
    std::atomic<double> m_VsyncTimestamp;
    std::atomic<double> m_VsyncDeadline;
    MainThreadCall m_MainThreadCall;
    VTMetalObserver* m_Observer;
    bool m_IsGPUCapturing;
    id<CAMetalDrawable> m_Drawable;
    const bool m_EnableNativeFullscreenScale = StreamingPreferences::get()->metalNativeFullscreen &&
                                             qgetenv("VT_METAL_NATIVE_SCALE") != "0";
    std::shared_ptr<LayerSyncState> m_LayerSyncState;
    std::atomic<uint64_t> m_LayerSizeGeneration{0};
    std::atomic<int> m_BackingWidth{0};
    std::atomic<int> m_BackingHeight{0};
    std::atomic<int> m_TargetDrawableWidth{0};
    std::atomic<int> m_TargetDrawableHeight{0};
    std::atomic<bool> m_LayerReducedActive{false};
    uint64_t m_SeenLayerSizeGeneration = 0;
    int m_LayerDriftSyncAttempts = 0;
    bool m_LayerReducedFromBacking = false;
    CGDirectDisplayID m_CachedDisplayId = kCGNullDirectDisplay;
    int m_CachedScreenBackingWidth = 0;
    int m_CachedScreenBackingHeight = 0;
    int m_CachedNativePixelWidth = 0;
    int m_CachedNativePixelHeight = 0;
    int m_LastLoggedTargetWidth = -1;
    int m_LastLoggedTargetHeight = -1;
    bool m_LastLoggedReduced = false;
#ifndef IMGUI_DISABLE
    bool m_ImGuiWasActive = false;
    bool m_DevUIWasVisible = false;
    bool m_ImGuiAcceptingEvents = true;
    int m_LastImGuiOutputFormat = -1;
#endif
};

IFFmpegRenderer* VTMetalRendererFactory::createRenderer(bool hwAccel) {
    return new VTMetalRenderer(hwAccel);
}

@implementation VTMetalObserver {
    VTMetalRenderer* _renderer;
    id _note;
    id _note2;
    NSMutableArray* _layerNotes;
}

- (id)initWithRenderer:(VTMetalRenderer *)renderer forWindow:(NSWindow *)window {
    self = [super init];
    if (self) {
        _renderer = renderer;
        _layerNotes = [[NSMutableArray alloc] init];

        void (^pauseIfHidden)(NSNotification*) = ^(NSNotification *note) {
            if (!_renderer) return;
            NSWindow* _window = (NSWindow *)note.object;
            bool shouldRender =
                _window.isVisible &&
                !_window.isMiniaturized &&
                (_window.occlusionState & NSWindowOcclusionStateVisible) != 0;
            _renderer->setPaused( !shouldRender );
        };

        void (^updateEDR)(NSNotification*) = ^(NSNotification *note) {
            if (!_renderer) return;
            NSScreen* screen = _renderer->getNSWindow().screen;
            if (screen) _renderer->setCurrentEDR(screen);
            _renderer->updateMetalLayerDrawableSize(true);
        };

        void (^updateLayerSize)(NSNotification*) = ^(NSNotification *note) {
            (void)note;
            if (!_renderer) return;
            _renderer->updateMetalLayerDrawableSize(false);
        };

        void (^updateLayerSizeAndDisplay)(NSNotification*) = ^(NSNotification *note) {
            (void)note;
            if (!_renderer) return;
            _renderer->updateMetalLayerDrawableSize(true);
        };

        // Pause rendering when off screen or hidden
        _note = [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowDidChangeOcclusionStateNotification
                                                                  object:window
                                                                   queue:[NSOperationQueue mainQueue]
                                                              usingBlock:pauseIfHidden];
        // Watch for EDR and screen scaling/mode changes
        _note2 = [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidChangeScreenParametersNotification
                                                                   object:NSApp
                                                                    queue:[NSOperationQueue mainQueue]
                                                               usingBlock:updateEDR];

        // Keep CAMetalLayer drawable sizing synchronized across SDL/AppKit resizes,
        // backing scale changes, monitor moves, and fullscreen transitions.
        NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
        [_layerNotes addObject:[nc addObserverForName:NSWindowDidResizeNotification
                                               object:window
                                                queue:[NSOperationQueue mainQueue]
                                           usingBlock:updateLayerSize]];
        [_layerNotes addObject:[nc addObserverForName:NSWindowDidEnterFullScreenNotification
                                               object:window
                                                queue:[NSOperationQueue mainQueue]
                                           usingBlock:updateLayerSize]];
        [_layerNotes addObject:[nc addObserverForName:NSWindowDidExitFullScreenNotification
                                               object:window
                                                queue:[NSOperationQueue mainQueue]
                                           usingBlock:updateLayerSize]];
        [_layerNotes addObject:[nc addObserverForName:NSWindowDidChangeBackingPropertiesNotification
                                               object:window
                                                queue:[NSOperationQueue mainQueue]
                                           usingBlock:updateLayerSizeAndDisplay]];
        [_layerNotes addObject:[nc addObserverForName:NSWindowDidChangeScreenNotification
                                               object:window
                                                queue:[NSOperationQueue mainQueue]
                                           usingBlock:updateLayerSizeAndDisplay]];
    }
    return self;
}

- (void)stop {
    if (_note) {
        [[NSNotificationCenter defaultCenter] removeObserver:_note];
        _note = nil;
    }
    if (_note2) {
        [[NSNotificationCenter defaultCenter] removeObserver:_note2];
        _note2 = nil;
    }
    if (_layerNotes) {
        for (id obs in _layerNotes) {
            [[NSNotificationCenter defaultCenter] removeObserver:obs];
        }
        [_layerNotes release];
        _layerNotes = nil;
    }
    _renderer = nullptr;
}

- (void)dealloc {
    [self stop];
    [super dealloc];
}

@end
