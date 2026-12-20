#pragma once
#include "plotdesc.h"
#include "streaming/floatbuffer.h"
#include "streaming/video/ffmpeg-renderers/renderer.h"

#include <array>
#include <atomic>
#include <mutex>

struct Plot {
    const PlotDesc& desc;
    FloatBuffer buffer;

    explicit Plot(const PlotDesc& d, std::size_t capacity = 512);
};

class ImGuiPlots
{
  public:
    static ImGuiPlots& instance();

#ifndef IMGUI_DISABLE
    // ImGui contexts and the SDL backend are shared by main and render threads.
    std::mutex& contextMutex() { return m_ContextMutex; }
    void ImGui_init(IFFmpegRenderer* renderer);
    void ImGui_deinit(IFFmpegRenderer* renderer);
#endif

    bool isEnabled()
    {
        return m_isEnabled.load(std::memory_order_relaxed);
    }

    void setEnabled(bool enabled)
    {
        m_isEnabled.store(enabled, std::memory_order_relaxed);
    }

    void clearData();
    void observeFloat(int plotId, float value);
    float observeFloatReturnAvg(int plotId, float value);

    Plot& get(int plotId)
    {
        return plots_[static_cast<std::size_t>(plotId)];
    }

    const Plot& get(int plotId) const
    {
        return plots_[static_cast<std::size_t>(plotId)];
    }

    std::array<Plot, PlotCount>& plots()
    {
        return plots_;
    }

    const std::array<Plot, PlotCount>& plots() const
    {
        return plots_;
    }

  private:
    ImGuiPlots();
    ~ImGuiPlots();

    std::array<Plot, PlotCount> plots_;
    std::atomic<bool> m_isEnabled;
    std::mutex m_ContextMutex;
};
