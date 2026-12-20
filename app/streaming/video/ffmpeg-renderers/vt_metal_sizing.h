#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <utility>

namespace VtMetalSizing {

struct MetalLayerSizingInput
{
    int windowLogicalWidth = 0;
    int windowLogicalHeight = 0;

    int backingWidth = 0;
    int backingHeight = 0;

    int screenLogicalWidth = 0;
    int screenLogicalHeight = 0;

    int screenBackingWidth = 0;
    int screenBackingHeight = 0;

    int nativePixelWidth = 0;
    int nativePixelHeight = 0;

    double backingScaleFactor = 1.0;
    bool isFullscreen = false;
    bool allowScaledFullscreenCap = true;
};

struct MetalLayerSizingDecision
{
    int targetDrawableWidth = 0;
    int targetDrawableHeight = 0;
    double targetContentsScale = 1.0;
    bool reducedFromBacking = false;
};

// Computes the target CAMetalLayer drawable pixel size and contentsScale.
// In scaled macOS HiDPI fullscreen modes where macOS renders to an oversized
// 2x backing surface and downscales to a smaller physical panel (e.g. 5504x2304
// backing on a 3440x1440 panel at 2752x1152 logical), this caps the drawable to
// the physical panel pixel density while preserving aspect ratio.
// All windowed, 1x, native-2x Retina, undersampled HiDPI, aspect-mismatched,
// or opt-out cases keep the unmodified SDL/AppKit backing dimensions.
inline MetalLayerSizingDecision computeTargetMetalLayerSize(const MetalLayerSizingInput& input)
{
    MetalLayerSizingDecision decision;
    if (input.backingWidth <= 0 || input.backingHeight <= 0) {
        return decision;
    }

    const double defaultScale = (input.backingScaleFactor > 0.0)
        ? input.backingScaleFactor
        : ((input.windowLogicalWidth > 0)
            ? static_cast<double>(input.backingWidth) / static_cast<double>(input.windowLogicalWidth)
            : 1.0);

    decision.targetDrawableWidth = input.backingWidth;
    decision.targetDrawableHeight = input.backingHeight;
    decision.targetContentsScale = defaultScale;
    decision.reducedFromBacking = false;

    if (!input.allowScaledFullscreenCap || !input.isFullscreen) {
        return decision;
    }

    if (input.backingScaleFactor <= 1.01) {
        return decision;
    }

    if (input.windowLogicalWidth <= 0 || input.windowLogicalHeight <= 0 ||
        input.screenLogicalWidth <= 0 || input.screenLogicalHeight <= 0 ||
        input.screenBackingWidth <= 0 || input.screenBackingHeight <= 0 ||
        input.nativePixelWidth <= 0 || input.nativePixelHeight <= 0) {
        return decision;
    }

    // Align native panel orientation with the active display orientation (e.g. 90/270 deg rotation).
    int orientedNativeW = input.nativePixelWidth;
    int orientedNativeH = input.nativePixelHeight;
    const bool screenIsPortrait = input.screenLogicalHeight > input.screenLogicalWidth;
    const bool nativeIsPortrait = input.nativePixelHeight > input.nativePixelWidth;
    if (screenIsPortrait != nativeIsPortrait) {
        std::swap(orientedNativeW, orientedNativeH);
    }

    // Only optimize when macOS's scaled HiDPI backing actually exceeds the physical panel.
    if (input.screenBackingWidth <= orientedNativeW && input.screenBackingHeight <= orientedNativeH) {
        return decision;
    }

    const double nativeScaleX = static_cast<double>(orientedNativeW) / static_cast<double>(input.screenLogicalWidth);
    const double nativeScaleY = static_cast<double>(orientedNativeH) / static_cast<double>(input.screenLogicalHeight);
    const double minScale = std::min(nativeScaleX, nativeScaleY);
    const double maxScale = std::max(nativeScaleX, nativeScaleY);

    // Require matching aspect ratio between the logical screen mode and physical panel (within 2%).
    if (minScale <= 0.0 || (maxScale - minScale) / maxScale > 0.02) {
        return decision;
    }

    // Never upscale above the current backing scale factor.
    if (maxScale >= input.backingScaleFactor - 0.01) {
        return decision;
    }

    // Guard against windows larger than the current screen (e.g. spanning or transient states).
    if (input.windowLogicalWidth > input.screenLogicalWidth ||
        input.windowLogicalHeight > input.screenLogicalHeight) {
        return decision;
    }

    int targetW = 0;
    int targetH = 0;
    if (input.windowLogicalWidth == input.screenLogicalWidth &&
        input.windowLogicalHeight == input.screenLogicalHeight) {
        targetW = orientedNativeW;
        targetH = orientedNativeH;
    }
    else {
        // Handles notched MacBook safe-area fullscreen where height is slightly inset below screen height.
        targetW = std::clamp(static_cast<int>(std::lround(static_cast<double>(input.windowLogicalWidth) * nativeScaleX)),
                             1, input.backingWidth);
        targetH = std::clamp(static_cast<int>(std::lround(static_cast<double>(input.windowLogicalHeight) * nativeScaleY)),
                             1, input.backingHeight);
    }

    if (targetW <= 0 || targetH <= 0 ||
        targetW >= input.backingWidth || targetH >= input.backingHeight) {
        return decision;
    }

    decision.targetDrawableWidth = targetW;
    decision.targetDrawableHeight = targetH;
    decision.targetContentsScale = std::max(
        1.0,
        static_cast<double>(targetW) / static_cast<double>(input.windowLogicalWidth));
    decision.reducedFromBacking = true;
    return decision;
}

// Synchronizes ImGui's FramebufferScale to the actual Metal drawable texture size
// while preserving ImGui's logical DisplaySize (and therefore SDL mouse mapping and widget sizes).
inline bool computeImGuiFramebufferScale(float displaySizeX,
                                         float displaySizeY,
                                         int drawableWidth,
                                         int drawableHeight,
                                         float& outScaleX,
                                         float& outScaleY)
{
    if (displaySizeX <= 0.0f || displaySizeY <= 0.0f ||
        drawableWidth <= 0 || drawableHeight <= 0) {
        return false;
    }

    float sx = static_cast<float>(drawableWidth) / displaySizeX;
    float sy = static_cast<float>(drawableHeight) / displaySizeY;

    // Guarantee ImGui_ImplMetal_RenderDrawData's fb_width/fb_height never exceed texture bounds.
    while (static_cast<int>(displaySizeX * sx) > drawableWidth) {
        sx = std::nextafter(sx, 0.0f);
    }
    while (static_cast<int>(displaySizeY * sy) > drawableHeight) {
        sy = std::nextafter(sy, 0.0f);
    }

    outScaleX = sx;
    outScaleY = sy;
    return true;
}

// Overlays are rasterized at fixed pixel sizes by OverlayManager; mapping them in
// backing coordinates while scaled fullscreen capping is active preserves identical
// on-screen size and corner alignment even when the Metal drawable is capped to
// native panel resolution. Otherwise, use the actual drawable size directly.
inline void selectOverlayCoordinateSpace(bool reducedFromBacking,
                                         int backingWidth,
                                         int backingHeight,
                                         int drawableWidth,
                                         int drawableHeight,
                                         int& outWidth,
                                         int& outHeight)
{
    if (reducedFromBacking && backingWidth > 0 && backingHeight > 0) {
        outWidth = backingWidth;
        outHeight = backingHeight;
    }
    else {
        outWidth = drawableWidth;
        outHeight = drawableHeight;
    }
}

inline bool shouldRefreshCachedDrawable(uint64_t currentGeneration,
                                        uint64_t seenGeneration,
                                        int cachedTextureWidth,
                                        int cachedTextureHeight,
                                        int targetDrawableWidth,
                                        int targetDrawableHeight)
{
    if (currentGeneration != seenGeneration) {
        return true;
    }
    if (cachedTextureWidth > 0 && cachedTextureHeight > 0 &&
        targetDrawableWidth > 0 && targetDrawableHeight > 0 &&
        (cachedTextureWidth != targetDrawableWidth || cachedTextureHeight != targetDrawableHeight)) {
        return true;
    }
    return false;
}

} // namespace VtMetalSizing
