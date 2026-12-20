// Standalone unit + macOS SDL2/Metal integration test for HiDPI Metal layer sizing.
// Compile & run (without touching build/sync):
//   clang++ -std=gnu++17 -O2 -Wall -Wextra -fobjc-arc \
//     -Iapp/streaming/video/ffmpeg-renderers -Ilibs/mac/include -Ilibs/mac/include/SDL2 \
//     -Llibs/mac/lib -Wl,-rpath,"$PWD/libs/mac/lib" -lSDL2 \
//     -framework Cocoa -framework CoreGraphics -framework Metal -framework QuartzCore \
//     tests/test_vt_metal_sizing.mm -o /tmp/test_vt_metal_sizing && \
//   MTL_DEBUG_LAYER=1 METAL_DEVICE_WRAPPER_TYPE=1 /tmp/test_vt_metal_sizing

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <simd/simd.h>

#include <SDL.h>
#include <SDL_syswm.h>

#include "vt_metal_sizing.h"

#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstdio>
#include <vector>

namespace {

struct Rect { float x, y, w, h; };

static void scaleSourceToDest(int srcW, int srcH, int dstW, int dstH, int& outX, int& outY, int& outW, int& outH)
{
    int scaledH = static_cast<int>(std::ceil(static_cast<float>(dstW) * srcH / srcW));
    int scaledW = static_cast<int>(std::ceil(static_cast<float>(dstH) * srcW / srcH));
    outX = 0;
    outY = 0;
    outW = dstW;
    outH = dstH;
    if (scaledH > dstH) {
        outX += (dstW - scaledW) / 2;
        outW = scaledW;
    }
    else {
        outY += (dstH - scaledH) / 2;
        outH = scaledH;
    }
}

static Rect toNdc(float x, float y, float w, float h, int vpW, int vpH)
{
    return {
        (x / (vpW / 2.0f)) - 1.0f,
        (y / (vpH / 2.0f)) - 1.0f,
        w / (vpW / 2.0f),
        h / (vpH / 2.0f)
    };
}

static bool approx(double a, double b, double eps = 1e-4)
{
    return std::fabs(a - b) <= eps;
}

static void testSizingDecisions()
{
    using namespace VtMetalSizing;

    // 1. Target LG 3440x1440 @ 100Hz, macOS 2752x1152 logical, 5504x2304 backing (fullscreen)
    {
        MetalLayerSizingInput in;
        in.windowLogicalWidth = 2752;
        in.windowLogicalHeight = 1152;
        in.backingWidth = 5504;
        in.backingHeight = 2304;
        in.screenLogicalWidth = 2752;
        in.screenLogicalHeight = 1152;
        in.screenBackingWidth = 5504;
        in.screenBackingHeight = 2304;
        in.nativePixelWidth = 3440;
        in.nativePixelHeight = 1440;
        in.backingScaleFactor = 2.0;
        in.isFullscreen = true;
        in.allowScaledFullscreenCap = true;

        auto d = computeTargetMetalLayerSize(in);
        assert(d.reducedFromBacking);
        assert(d.targetDrawableWidth == 3440);
        assert(d.targetDrawableHeight == 1440);
        assert(approx(d.targetContentsScale, 1.25));

        // Opt-out restores full 5504x2304 backing
        in.allowScaledFullscreenCap = false;
        auto optOut = computeTargetMetalLayerSize(in);
        assert(!optOut.reducedFromBacking);
        assert(optOut.targetDrawableWidth == 5504);
        assert(optOut.targetDrawableHeight == 2304);
        assert(approx(optOut.targetContentsScale, 2.0));

        // Windowed on the same LG display preserves existing HiDPI backing behavior
        in.allowScaledFullscreenCap = true;
        in.isFullscreen = false;
        in.windowLogicalWidth = 1720;
        in.windowLogicalHeight = 720;
        in.backingWidth = 3440;
        in.backingHeight = 1440;
        auto win = computeTargetMetalLayerSize(in);
        assert(!win.reducedFromBacking);
        assert(win.targetDrawableWidth == 3440);
        assert(win.targetDrawableHeight == 1440);
        assert(approx(win.targetContentsScale, 2.0));
    }

    // 2. LG 3440x1440 @ 1x native (non-HiDPI) -> unchanged
    {
        MetalLayerSizingInput in;
        in.windowLogicalWidth = 3440;
        in.windowLogicalHeight = 1440;
        in.backingWidth = 3440;
        in.backingHeight = 1440;
        in.screenLogicalWidth = 3440;
        in.screenLogicalHeight = 1440;
        in.screenBackingWidth = 3440;
        in.screenBackingHeight = 1440;
        in.nativePixelWidth = 3440;
        in.nativePixelHeight = 1440;
        in.backingScaleFactor = 1.0;
        in.isFullscreen = true;

        auto d = computeTargetMetalLayerSize(in);
        assert(!d.reducedFromBacking);
        assert(d.targetDrawableWidth == 3440);
        assert(d.targetDrawableHeight == 1440);
        assert(approx(d.targetContentsScale, 1.0));
    }

    // 3. LG 3440x1440 rotated 90 deg (portrait) with unrotated CG native mode
    {
        MetalLayerSizingInput in;
        in.windowLogicalWidth = 1152;
        in.windowLogicalHeight = 2752;
        in.backingWidth = 2304;
        in.backingHeight = 5504;
        in.screenLogicalWidth = 1152;
        in.screenLogicalHeight = 2752;
        in.screenBackingWidth = 2304;
        in.screenBackingHeight = 5504;
        in.nativePixelWidth = 3440;
        in.nativePixelHeight = 1440;
        in.backingScaleFactor = 2.0;
        in.isFullscreen = true;

        auto d = computeTargetMetalLayerSize(in);
        assert(d.reducedFromBacking);
        assert(d.targetDrawableWidth == 1440);
        assert(d.targetDrawableHeight == 3440);
        assert(approx(d.targetContentsScale, 1.25));
    }

    // 4. Aspect-mismatched 16:9 scaled mode (1920x1080) on 21:9 3440x1440 panel -> unchanged
    {
        MetalLayerSizingInput in;
        in.windowLogicalWidth = 1920;
        in.windowLogicalHeight = 1080;
        in.backingWidth = 3840;
        in.backingHeight = 2160;
        in.screenLogicalWidth = 1920;
        in.screenLogicalHeight = 1080;
        in.screenBackingWidth = 3840;
        in.screenBackingHeight = 2160;
        in.nativePixelWidth = 3440;
        in.nativePixelHeight = 1440;
        in.backingScaleFactor = 2.0;
        in.isFullscreen = true;

        auto d = computeTargetMetalLayerSize(in);
        assert(!d.reducedFromBacking);
        assert(d.targetDrawableWidth == 3840);
        assert(d.targetDrawableHeight == 2160);
    }

    // 5. MacBook Air M3 Built-in Retina 2560x1664 @ 1710x1112 ("More Space"), full & notched fullscreen
    {
        MetalLayerSizingInput in;
        in.windowLogicalWidth = 1710;
        in.windowLogicalHeight = 1112;
        in.backingWidth = 3420;
        in.backingHeight = 2224;
        in.screenLogicalWidth = 1710;
        in.screenLogicalHeight = 1112;
        in.screenBackingWidth = 3420;
        in.screenBackingHeight = 2224;
        in.nativePixelWidth = 2560;
        in.nativePixelHeight = 1664;
        in.backingScaleFactor = 2.0;
        in.isFullscreen = true;

        auto full = computeTargetMetalLayerSize(in);
        assert(full.reducedFromBacking);
        assert(full.targetDrawableWidth == 2560);
        assert(full.targetDrawableHeight == 1664);

        // Below-notch safe-area fullscreen preserves aspect ratio without vertical stretch
        in.windowLogicalHeight = 1075;
        in.backingHeight = 2150;
        auto notched = computeTargetMetalLayerSize(in);
        assert(notched.reducedFromBacking);
        assert(notched.targetDrawableWidth == 2560);
        assert(notched.targetDrawableHeight == 1609);
        double logicalAspect = 1710.0 / 1075.0;
        double drawableAspect = static_cast<double>(notched.targetDrawableWidth) / notched.targetDrawableHeight;
        assert(std::fabs(logicalAspect - drawableAspect) / logicalAspect < 0.001);
    }

    // 6. Native 2x Retina (5K Studio Display 5120x2880 @ 2560x1440) -> unchanged
    {
        MetalLayerSizingInput in;
        in.windowLogicalWidth = 2560;
        in.windowLogicalHeight = 1440;
        in.backingWidth = 5120;
        in.backingHeight = 2880;
        in.screenLogicalWidth = 2560;
        in.screenLogicalHeight = 1440;
        in.screenBackingWidth = 5120;
        in.screenBackingHeight = 2880;
        in.nativePixelWidth = 5120;
        in.nativePixelHeight = 2880;
        in.backingScaleFactor = 2.0;
        in.isFullscreen = true;

        auto d = computeTargetMetalLayerSize(in);
        assert(!d.reducedFromBacking);
        assert(d.targetDrawableWidth == 5120);
        assert(d.targetDrawableHeight == 2880);
    }

    // 7. 4K 3840x2160 @ 2560x1440 HiDPI (5120x2880 backing) -> 3840x2160; Larger Text 1504x846 -> unchanged
    {
        MetalLayerSizingInput in;
        in.windowLogicalWidth = 2560;
        in.windowLogicalHeight = 1440;
        in.backingWidth = 5120;
        in.backingHeight = 2880;
        in.screenLogicalWidth = 2560;
        in.screenLogicalHeight = 1440;
        in.screenBackingWidth = 5120;
        in.screenBackingHeight = 2880;
        in.nativePixelWidth = 3840;
        in.nativePixelHeight = 2160;
        in.backingScaleFactor = 2.0;
        in.isFullscreen = true;

        auto d = computeTargetMetalLayerSize(in);
        assert(d.reducedFromBacking);
        assert(d.targetDrawableWidth == 3840);
        assert(d.targetDrawableHeight == 2160);
        assert(approx(d.targetContentsScale, 1.5));

        in.windowLogicalWidth = 1504;
        in.windowLogicalHeight = 846;
        in.backingWidth = 3008;
        in.backingHeight = 1692;
        in.screenLogicalWidth = 1504;
        in.screenLogicalHeight = 846;
        in.screenBackingWidth = 3008;
        in.screenBackingHeight = 1692;
        auto largerText = computeTargetMetalLayerSize(in);
        assert(!largerText.reducedFromBacking);
        assert(largerText.targetDrawableWidth == 3008);
        assert(largerText.targetDrawableHeight == 1692);
    }

    // 8. Missing native mode (e.g. mirrored or virtual display) -> unchanged
    {
        MetalLayerSizingInput in;
        in.windowLogicalWidth = 2752;
        in.windowLogicalHeight = 1152;
        in.backingWidth = 5504;
        in.backingHeight = 2304;
        in.screenLogicalWidth = 2752;
        in.screenLogicalHeight = 1152;
        in.screenBackingWidth = 5504;
        in.screenBackingHeight = 2304;
        in.nativePixelWidth = 0;
        in.nativePixelHeight = 0;
        in.backingScaleFactor = 2.0;
        in.isFullscreen = true;

        auto d = computeTargetMetalLayerSize(in);
        assert(!d.reducedFromBacking);
        assert(d.targetDrawableWidth == 5504);
        assert(d.targetDrawableHeight == 2304);
    }

    printf("[PASS] testSizingDecisions\n");
}

static void testVideoOverlaysImGuiAndCache()
{
    using namespace VtMetalSizing;

    // 1. Video NDC aspect ratio preservation: 2560x1440 (16:9) inside 3440x1440 (21:9) vs 5504x2304
    {
        int x1, y1, w1, h1, x2, y2, w2, h2;
        scaleSourceToDest(2560, 1440, 3440, 1440, x1, y1, w1, h1);
        scaleSourceToDest(2560, 1440, 5504, 2304, x2, y2, w2, h2);
        assert(x1 == 440 && y1 == 0 && w1 == 2560 && h1 == 1440);
        Rect r1 = toNdc(x1, y1, w1, h1, 3440, 1440);
        Rect r2 = toNdc(x2, y2, w2, h2, 5504, 2304);
        assert(approx(r1.x, r2.x, 1e-3) && approx(r1.y, r2.y, 1e-3));
        assert(approx(r1.w, r2.w, 1e-3) && approx(r1.h, r2.h, 1e-3));
    }

    // 2. Overlay NDC bit-for-bit invariance when reduced from 5504x2304 -> 3440x1440
    {
        int ow = 0, oh = 0;
        selectOverlayCoordinateSpace(true, 5504, 2304, 3440, 1440, ow, oh);
        assert(ow == 5504 && oh == 2304);

        const float texW = 640.0f, texH = 140.0f;
        Rect debugReduced = toNdc(0, oh - texH, texW, texH, ow, oh);
        Rect debugOrig = toNdc(0, 2304 - texH, texW, texH, 5504, 2304);
        assert(debugReduced.x == debugOrig.x && debugReduced.y == debugOrig.y &&
               debugReduced.w == debugOrig.w && debugReduced.h == debugOrig.h);

        Rect statusReduced = toNdc(0, 0, texW, texH, ow, oh);
        Rect statusOrig = toNdc(0, 0, texW, texH, 5504, 2304);
        assert(statusReduced.x == statusOrig.x && statusReduced.y == statusOrig.y &&
               statusReduced.w == statusOrig.w && statusReduced.h == statusOrig.h);

        // When NOT reduced (windowed), uses live drawable dimensions directly
        selectOverlayCoordinateSpace(false, 2560, 1440, 3200, 1800, ow, oh);
        assert(ow == 3200 && oh == 1800);
    }

    // 3. ImGui FramebufferScale safety sweep (ensures Metal scissor/viewport never exceed texture bounds)
    {
        struct Case { float dx, dy; int tw, th; };
        std::vector<Case> cases = {
            {2752, 1152, 3440, 1440},
            {1710, 1112, 2560, 1664},
            {1710, 1075, 2560, 1609},
            {2560, 1440, 3840, 2160},
            {3008, 1692, 3840, 2160},
            {1280, 720, 2560, 1440},
        };
        for (int i = 0; i < 5000; i++) {
            float dx = static_cast<float>(320 + (i * 37) % 3800);
            float dy = static_cast<float>(200 + (i * 53) % 2100);
            int tw = 320 + (i * 71) % 6000;
            int th = 200 + (i * 89) % 3500;
            cases.push_back({dx, dy, tw, th});
        }
        for (const auto& c : cases) {
            float sx = 0.0f, sy = 0.0f;
            assert(computeImGuiFramebufferScale(c.dx, c.dy, c.tw, c.th, sx, sy));
            int fbW = static_cast<int>(c.dx * sx);
            int fbH = static_cast<int>(c.dy * sy);
            assert(fbW >= 1 && fbW <= c.tw);
            assert(fbH >= 1 && fbH <= c.th);
            assert(c.tw - fbW <= 1);
            assert(c.th - fbH <= 1);
        }
        float sx = 1.0f, sy = 1.0f;
        assert(!computeImGuiFramebufferScale(0.0f, 100.0f, 100, 100, sx, sy));
    }

    // 4. Cached drawable validation logic
    {
        assert(!shouldRefreshCachedDrawable(1, 1, 3440, 1440, 3440, 1440));
        assert(shouldRefreshCachedDrawable(2, 1, 3440, 1440, 3440, 1440));  // generation changed
        assert(shouldRefreshCachedDrawable(1, 1, 5504, 2304, 3440, 1440));  // stale cached size
        assert(!shouldRefreshCachedDrawable(1, 1, 0, 0, 3440, 1440));       // no cached drawable yet
    }

    printf("[PASS] testVideoOverlaysImGuiAndCache\n");
}

static void testLiveDisplaysAndMetalPipeline()
{
    // 1. Verify against REAL attached macOS displays on this machine
    [NSApplication sharedApplication];
    bool sawLG = false;
    for (NSScreen* screen in [NSScreen screens]) {
        NSNumber* num = screen.deviceDescription[@"NSScreenNumber"];
        CGDirectDisplayID did = [num unsignedIntValue];
        CGDisplayModeRef curMode = CGDisplayCopyDisplayMode(did);
        int screenBackingW = curMode ? static_cast<int>(CGDisplayModeGetPixelWidth(curMode)) : 0;
        int screenBackingH = curMode ? static_cast<int>(CGDisplayModeGetPixelHeight(curMode)) : 0;
        if (curMode) CGDisplayModeRelease(curMode);

        NSDictionary* opts = @{ (__bridge NSString*)kCGDisplayShowDuplicateLowResolutionModes: @YES };
        CFArrayRef modes = CGDisplayCopyAllDisplayModes(did, (__bridge CFDictionaryRef)opts);
        int nativeW = 0, nativeH = 0;
        uint64_t bestPx = 0;
        for (CFIndex i = 0; modes && i < CFArrayGetCount(modes); i++) {
            CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
            if (CGDisplayModeGetIOFlags(m) & kDisplayModeNativeFlag) {
                uint64_t pw = CGDisplayModeGetPixelWidth(m);
                uint64_t ph = CGDisplayModeGetPixelHeight(m);
                if (pw * ph > bestPx) { bestPx = pw * ph; nativeW = (int)pw; nativeH = (int)ph; }
            }
        }
        if (modes) CFRelease(modes);

        VtMetalSizing::MetalLayerSizingInput in;
        in.screenLogicalWidth = static_cast<int>(std::lround(screen.frame.size.width));
        in.screenLogicalHeight = static_cast<int>(std::lround(screen.frame.size.height));
        in.windowLogicalWidth = in.screenLogicalWidth;
        in.windowLogicalHeight = in.screenLogicalHeight;
        in.backingScaleFactor = screen.backingScaleFactor;
        in.backingWidth = static_cast<int>(std::lround(screen.frame.size.width * screen.backingScaleFactor));
        in.backingHeight = static_cast<int>(std::lround(screen.frame.size.height * screen.backingScaleFactor));
        in.screenBackingWidth = screenBackingW;
        in.screenBackingHeight = screenBackingH;
        in.nativePixelWidth = nativeW;
        in.nativePixelHeight = nativeH;
        in.isFullscreen = true;
        in.allowScaledFullscreenCap = true;

        auto d = VtMetalSizing::computeTargetMetalLayerSize(in);
        printf("  Live display '%s': logical=%dx%d backing=%dx%d native=%dx%d -> fullscreen target=%dx%d (scale=%.3f reduced=%d)\n",
               screen.localizedName.UTF8String,
               in.screenLogicalWidth, in.screenLogicalHeight,
               in.backingWidth, in.backingHeight,
               nativeW, nativeH,
               d.targetDrawableWidth, d.targetDrawableHeight,
               d.targetContentsScale, d.reducedFromBacking ? 1 : 0);

        if (nativeW == 3440 && nativeH == 1440 && in.backingWidth == 5504 && in.backingHeight == 2304) {
            sawLG = true;
            assert(d.reducedFromBacking);
            assert(d.targetDrawableWidth == 3440 && d.targetDrawableHeight == 1440);
            assert(approx(d.targetContentsScale, 1.25));
        }
    }
    if (sawLG) {
        printf("  [OK] Verified live LG 3440x1440 @ 2752x1152/5504x2304 -> 3440x1440\n");
    }

    // 2. Real SDL2 (vendored libs/mac/lib/libSDL2.dylib) + CAMetalLayer + actual vt_renderer.metal shaders
    assert(SDL_Init(SDL_INIT_VIDEO) == 0);
    SDL_Window* win = SDL_CreateWindow("vt_metal_sizing_test", 100, 100, 1376, 576,
                                       SDL_WINDOW_HIDDEN | SDL_WINDOW_ALLOW_HIGHDPI | SDL_WINDOW_RESIZABLE | SDL_WINDOW_METAL);
    assert(win != nullptr);
    SDL_MetalView mv = SDL_Metal_CreateView(win);
    assert(mv != nullptr);
    CAMetalLayer* layer = (__bridge CAMetalLayer*)SDL_Metal_GetLayer(mv);
    assert(layer != nil);

    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    assert(dev != nil);
    layer.device = dev;
    layer.maximumDrawableCount = 3;
    layer.opaque = YES;

    NSError* err = nil;
    NSString* shaderSrc = [NSString stringWithContentsOfFile:@"app/shaders/vt_renderer.metal"
                                                    encoding:NSUTF8StringEncoding error:&err];
    assert(shaderSrc != nil && err == nil);
    id<MTLLibrary> lib = [dev newLibraryWithSource:shaderSrc options:nil error:&err];
    assert(lib != nil && err == nil);
    id<MTLCommandQueue> queue = [dev newCommandQueue];

    // Test SDR (BGRA8Unorm + Rec.709), HDR PQ (BGR10A2Unorm + PQ + EDR), and HDR Linear (RGBA16Float + EDR)
    struct FormatCase {
        const char* name;
        MTLPixelFormat fmt;
        CFStringRef csName;
        NSString* frag;
        bool edr;
    } formats[] = {
        {"SDR BGRA8Unorm", MTLPixelFormatBGRA8Unorm, kCGColorSpaceITUR_709, @"ps_draw_biplanar", false},
        {"HDR BGR10A2Unorm PQ", MTLPixelFormatBGR10A2Unorm, kCGColorSpaceITUR_2100_PQ, @"ps_draw_biplanar", true},
        {"HDR RGBA16Float Linear", MTLPixelFormatRGBA16Float, kCGColorSpaceITUR_2100_PQ, @"ps_draw_linear", true},
    };

    MTLTextureDescriptor* yDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:3440 height:1440 mipmapped:NO];
    yDesc.storageMode = MTLStorageModePrivate; yDesc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> yTex = [dev newTextureWithDescriptor:yDesc];
    MTLTextureDescriptor* uvDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm width:3440 height:1440 mipmapped:NO];
    uvDesc.storageMode = MTLStorageModePrivate; uvDesc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> uvTex = [dev newTextureWithDescriptor:uvDesc];

    struct { simd_float4 p; simd_float2 t; } verts[4] = {
        {{-1,-1,0,1},{0,1}}, {{-1,1,0,1},{0,0}}, {{1,-1,0,1},{1,1}}, {{1,1,0,1},{1,0}}
    };
    id<MTLBuffer> vbuf = [dev newBufferWithBytes:verts length:sizeof(verts) options:MTLResourceStorageModeShared];
    uint8_t cscZero[64] = {0};
    id<MTLBuffer> cbuf = [dev newBufferWithBytes:cscZero length:sizeof(cscZero) options:MTLResourceStorageModeShared];

    for (const auto& fc : formats) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layer.wantsExtendedDynamicRangeContent = fc.edr ? YES : NO;
        layer.pixelFormat = fc.fmt;
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(fc.csName);
        layer.colorspace = cs;
        CGColorSpaceRelease(cs);
        layer.contentsScale = 1.25;
        layer.drawableSize = CGSizeMake(3440, 1440);
        [CATransaction commit];

        id<CAMetalDrawable> drawable = [layer nextDrawable];
        assert(drawable != nil);
        assert(drawable.texture.width == 3440 && drawable.texture.height == 1440);

        MTLRenderPipelineDescriptor* pd = [[MTLRenderPipelineDescriptor alloc] init];
        pd.vertexFunction = [lib newFunctionWithName:@"vs_draw"];
        pd.fragmentFunction = [lib newFunctionWithName:fc.frag];
        pd.colorAttachments[0].pixelFormat = fc.fmt;
        id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        assert(pso != nil && err == nil);

        MTLRenderPassDescriptor* rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture = drawable.texture;
        rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

        id<MTLCommandBuffer> cmd = [queue commandBuffer];
        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd];
        [enc setRenderPipelineState:pso];
        [enc setFragmentTexture:yTex atIndex:0];
        [enc setFragmentTexture:uvTex atIndex:1];
        [enc setVertexBuffer:vbuf offset:0 atIndex:0];
        [enc setFragmentBuffer:cbuf offset:0 atIndex:0];
        if (fc.fmt == MTLPixelFormatRGBA16Float) {
            float edr = 2.0f, refW = 203.0f, maxN = 1000.0f;
            [enc setFragmentBytes:&edr length:sizeof(float) atIndex:1];
            [enc setFragmentBytes:&refW length:sizeof(float) atIndex:2];
            [enc setFragmentBytes:&maxN length:sizeof(float) atIndex:3];
        }
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];

        // Simulate ImGui viewport + scissor using computeImGuiFramebufferScale (must pass Metal Validation!)
        float sx = 1.0f, sy = 1.0f;
        assert(VtMetalSizing::computeImGuiFramebufferScale(2752.0f, 1152.0f,
                                                           (int)drawable.texture.width, (int)drawable.texture.height,
                                                           sx, sy));
        int fbW = static_cast<int>(2752.0f * sx);
        int fbH = static_cast<int>(1152.0f * sy);
        MTLViewport vp = { 0.0, 0.0, static_cast<double>(2752.0f * sx), static_cast<double>(1152.0f * sy), 0.0, 1.0 };
        MTLScissorRect sr = { 0, 0, static_cast<NSUInteger>(fbW), static_cast<NSUInteger>(fbH) };
        [enc setViewport:vp];
        [enc setScissorRect:sr];

        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        assert(cmd.status == MTLCommandBufferStatusCompleted);
        printf("  [OK] Rendered %s into 3440x1440 CAMetalDrawable + ImGui viewport/scissor (%dx%d)\n",
               fc.name, fbW, fbH);
    }

    // 3. Test SDL resize + NSWindowDidResizeNotification re-sync + stale pre-fetched drawable replacement
    SDL_SysWMinfo wmInfo;
    SDL_VERSION(&wmInfo.version);
    assert(SDL_GetWindowWMInfo(win, &wmInfo) && wmInfo.subsystem == SDL_SYSWM_COCOA);
    NSWindow* nswin = wmInfo.info.cocoa.window;

    // Pre-fetch a 3440x1440 drawable (simulating presentFrame()'s nextDrawable(true))
    id<CAMetalDrawable> cachedDrawable = [layer nextDrawable];
    assert(cachedDrawable.texture.width == 3440 && cachedDrawable.texture.height == 1440);

    __block uint64_t layerGen = 1;
    uint64_t seenGen = 1;
    __block int targetW = 3440, targetH = 1440;

    id obs = [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowDidResizeNotification
                                                               object:nswin
                                                                queue:[NSOperationQueue mainQueue]
                                                           usingBlock:^(NSNotification* n) {
        (void)n;
        // Simulate returning to windowed mode on resize (restoring full 2x backing)
        int bw = 0, bh = 0;
        SDL_Metal_GetDrawableSize(win, &bw, &bh);
        targetW = bw;
        targetH = bh;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layer.contentsScale = nswin.backingScaleFactor;
        layer.drawableSize = CGSizeMake(bw, bh);
        [CATransaction commit];
        layerGen++;
    }];

    SDL_SetWindowSize(win, 1000, 500);
    SDL_PumpEvents();
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.03]];

    assert(VtMetalSizing::shouldRefreshCachedDrawable(
        layerGen, seenGen,
        (int)cachedDrawable.texture.width, (int)cachedDrawable.texture.height,
        targetW, targetH));

    // Discard stale cached drawable and acquire fresh one
    cachedDrawable = nil;
    seenGen = layerGen;
    id<CAMetalDrawable> freshDrawable = [layer nextDrawable];
    assert(freshDrawable != nil);
    assert((int)freshDrawable.texture.width == targetW && (int)freshDrawable.texture.height == targetH);
    assert(!VtMetalSizing::shouldRefreshCachedDrawable(
        layerGen, seenGen,
        (int)freshDrawable.texture.width, (int)freshDrawable.texture.height,
        targetW, targetH));
    printf("  [OK] Resize & stale drawable cache replacement verified (%dx%d -> %lux%lu)\n",
           3440, 1440, (unsigned long)freshDrawable.texture.width, (unsigned long)freshDrawable.texture.height);

    [[NSNotificationCenter defaultCenter] removeObserver:obs];
    freshDrawable = nil;
    SDL_Metal_DestroyView(mv);
    SDL_DestroyWindow(win);
    SDL_Quit();

    printf("[PASS] testLiveDisplaysAndMetalPipeline\n");
}

} // namespace

int main()
{
    @autoreleasepool {
        testSizingDecisions();
        testVideoOverlaysImGuiAndCache();
        testLiveDisplaysAndMetalPipeline();
    }
    printf("ALL TESTS PASSED\n");
    return 0;
}
