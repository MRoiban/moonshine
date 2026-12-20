#pragma once

#include <algorithm>
#include <array>
#include <cstdint>

// Adapted from yozcinar/moonlight-qt patch 0049. Compare the spacing of
// completed frames with their 90 kHz host timestamps. Absolute clock offsets
// cancel. Host scheduling and reassembly jitter can also affect the estimate.
class DelayTrend
{
public:
    // Return true for a new estimate, at most once per 40 ms group.
    bool update(uint64_t arrivalUs, uint32_t rtp)
    {
        if (!arrivalUs) {
            return false;
        }
        // Unsigned subtraction handles the 32-bit RTP timestamp wrap.
        if (!m_LastArrival || arrivalUs - m_LastArrival > 2000000 ||
                rtp - m_LastRtp > 90000) {
            *this = {};
            m_GroupArrival = arrivalUs;
            m_GroupRtp = rtp;
        }
        m_LastArrival = arrivalUs;
        m_LastRtp = rtp;

        const auto elapsed = arrivalUs - m_GroupArrival;
        const uint32_t ticks = rtp - m_GroupRtp;
        if (elapsed < 40000 || !ticks) {
            return false;
        }
        m_GroupArrival = arrivalUs;
        m_GroupRtp = rtp;
        m_DelayMs += elapsed / 1000.0 - ticks / 90.0;
        m_SmoothedMs += m_Count ? 0.1 * (m_DelayMs - m_SmoothedMs) : m_DelayMs;

        m_Points[m_Next] = {arrivalUs, m_SmoothedMs};
        m_Next = (m_Next + 1) % m_Points.size();
        m_Count = std::min(m_Count + 1, m_Points.size());
        if (!ready()) {
            return false;
        }

        // Least-squares slope relative to the newest sample, in ms/s.
        double x = 0, y = 0, xx = 0, xy = 0;
        for (size_t i = 0; i < m_Count; ++i) {
            const double t = -(double)(arrivalUs - m_Points[i].arrivalUs) / 1000000.0;
            x += t;
            y += m_Points[i].delayMs;
            xx += t * t;
            xy += t * m_Points[i].delayMs;
        }
        m_Slope = std::clamp((m_Count * xy - x * y) / (m_Count * xx - x * x), -500.0, 500.0);
        return true;
    }

    bool ready() const { return m_Count >= 6; }
    double slopeMsPerSec() const { return m_Slope; }

private:
    struct Point { uint64_t arrivalUs; double delayMs; };
    std::array<Point, 20> m_Points{};
    size_t m_Next = 0, m_Count = 0;
    uint64_t m_LastArrival = 0, m_GroupArrival = 0;
    uint32_t m_LastRtp = 0, m_GroupRtp = 0;
    double m_DelayMs = 0, m_SmoothedMs = 0, m_Slope = 0;
};
