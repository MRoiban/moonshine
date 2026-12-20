#pragma once

#include <array>
#include <cstddef>
#include <cstdint>

// Fixed storage, no sorting or allocation on the frame path. Resolution is
// 0.1 ms through 40 ms, 1 ms through 200 ms, then 10 ms through one second.
// Percentiles return the bucket's upper edge, or Overflow for longer stalls.
struct LatencyHistogram
{
    static constexpr uint32_t Overflow = 1000001;
    std::array<uint32_t, 642> bins{};
    uint32_t samples = 0;

    void add(uint64_t us)
    {
        size_t index;
        if (us <= 40000) {
            index = (us + 99) / 100;
        }
        else if (us <= 200000) {
            index = 400 + (us - 40000 + 999) / 1000;
        }
        else if (us <= 1000000) {
            index = 560 + (us - 200000 + 9999) / 10000;
        }
        else {
            index = bins.size() - 1;
        }
        ++bins[index];
        ++samples;
    }

    void merge(const LatencyHistogram& other)
    {
        if (!other.samples) return;
        for (size_t i = 0; i < bins.size(); ++i) {
            bins[i] += other.bins[i];
        }
        samples += other.samples;
    }

    uint32_t percentile(unsigned percent) const
    {
        if (!samples) return 0;
        const auto rank = (uint64_t(samples) * percent + 99) / 100;
        uint32_t seen = 0;
        for (uint32_t i = 0; i < bins.size() - 1; ++i) {
            seen += bins[i];
            if (seen >= rank) {
                if (i <= 400) return i * 100;
                if (i <= 560) return 40000 + (i - 400) * 1000;
                return 200000 + (i - 560) * 10000;
            }
        }
        return Overflow;
    }
};
