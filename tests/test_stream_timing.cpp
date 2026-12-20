#include "../app/streaming/audio/recovery.h"
#include "../app/streaming/delaytrend.h"
#include "../app/streaming/latencyhistogram.h"
#include <cassert>
#include <cmath>

static double trendAt(int spacingUs, uint32_t firstRtp)
{
    DelayTrend trend;
    // 100 FPS host, with an occasional frame lost in transit.
    for (unsigned i = 0; i < 500; ++i) {
        if (i % 39 != 13) {
            trend.update(1000000ULL + i * spacingUs, firstRtp + i * 900);
        }
    }
    assert(trend.ready());
    return trend.slopeMsPerSec();
}

int main()
{
    assert(std::abs(trendAt(10000, 0)) < 0.001);
    assert(std::abs(trendAt(10000, UINT32_MAX - 90000)) < 0.001);
    assert(std::abs(trendAt(10100, 0) - 1000.0 / 101) < 0.1);
    assert(std::abs(trendAt(9900, 0) + 1000.0 / 99) < 0.1);

    DelayTrend trend;
    for (int i = 0; i < 100; ++i) {
        trend.update(1000000 + i * 40000, 90000 + i * 3600);
    }
    assert(trend.ready());
    assert(!trend.update(5000000, 0)); // Host clock restarted
    assert(!trend.ready());
    for (int i = 1; i < 12; ++i) {
        trend.update(5000000 + i * 40000, i * 3600);
    }
    assert(trend.ready());
    assert(!trend.update(9000000, 43200)); // Long receive gap
    assert(!trend.ready());

    LatencyHistogram samples;
    assert(samples.percentile(95) == 0);
    for (uint64_t t : {0, 100, 39900, 40000, 41000, 200000, 210000, 1000000}) {
        LatencyHistogram bucket;
        bucket.add(t);
        assert(bucket.percentile(99) == t);
    }
    for (unsigned i = 0; i < 100; ++i) samples.add(i * 100 + 1);
    assert(samples.percentile(50) == 5000);
    assert(samples.percentile(95) == 9500);
    assert(samples.percentile(99) == 9900);
    LatencyHistogram stalls;
    stalls.add(UINT64_MAX);
    stalls.add(1000001);
    samples.merge(stalls);
    assert(samples.samples == 102 && samples.percentile(99) == LatencyHistogram::Overflow);
    assert(samples.percentile(50) == 5100);
    samples = {};
    assert(samples.samples == 0);
    samples.add(40001);
    assert(samples.percentile(50) == 41000);

    AudioRecovery recovery;
    assert(recovery.canRetry(0));
    recovery.failed(5000);
    assert(!recovery.canRetry(1004999));
    assert(recovery.canRetry(1005000));
    for (int queued = 0; queued <= 30; ++queued) {
        recovery.reopened(queued);
        for (int i = 1; i < queued; ++i) {
            assert(recovery.discard(queued - i));
        }
        assert(!recovery.draining());
        assert(!recovery.discard(0));
    }
    recovery.reopened(30);
    assert(!recovery.discard(0)); // Queue was flushed while reopening
    assert(!recovery.draining());
}
